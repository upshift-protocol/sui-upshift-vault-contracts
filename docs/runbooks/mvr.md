# Register the core package in the Move Registry

Each PAS vault's transfer template names the core package `@upshiftfinance/vault`. A wallet that builds a share transfer resolves the name to the latest package version through the [Move Registry](https://docs.sui.io/sui-stack/mvr) (MVR), so templates never change when the package is upgraded. The name resolves only after this registration, so do it once per network, before the first PAS vault on that network ([create a vault](create-vault.md)). Without it, nothing on chain breaks: wallets just cannot build share transfers.

MVR follows later upgrades through the UpgradeCap, so no step is needed per upgrade.

## Decide first

- **The name lives on mainnet.** The registry is a mainnet object, so steps 2 to 4 run on mainnet even for the testnet entry. Step 1 runs on each network.
- **`NAME_OWNER`** holds the `upshiftfinance.sui` SuiNS registration NFT. Step 2 moves the name's AppCap to `ADMIN`, so that `ADMIN` signs the rest.
- **Order.** The testnet entry needs step 1 on testnet, then steps 2 and 4 on mainnet. It does not wait for the mainnet publish: `set_network` does not look at the name's mainnet package. Step 3 waits for [the mainnet publish](initial-publish.md) and step 1 on mainnet. Wallets resolve the name on mainnet only after step 3.
- **Step 3 cannot be undone.** Once assigned, the mainnet package stays with the name. The testnet entry in step 4 can be replaced with `move_registry::unset_network` and `set_network`.

## Before you start

- [ ] The core package is published on the network you run the step on ([initial publish](initial-publish.md)), and its records are in `deployments/<network>/core`. Steps 2 and 4 on mainnet need only the testnet records and may run before the mainnet publish (see Order).
- [ ] `ADMIN` holds the UpgradeCap and SUI for gas. `NAME_OWNER` holds the `upshiftfinance.sui` NFT and SUI for gas. Keys are in the client's keystore, or the wallets can sign ([signing](README.md#signing)).
- [ ] The Sui CLI is 1.81.1 or later. It resolves `@mvr/...` call targets on mainnet and testnet.

At the repository root, set up the shell:

```sh
source docs/runbooks/functions.sh
NETWORK=testnet                   # or mainnet
sui client switch --env "${NETWORK}"
load_ids                          # sets and prints the IDs of the core
ADMIN=0x...                       # holds the UpgradeCap
NAME_OWNER=0x...                  # holds the upshiftfinance.sui NFT
MVR_REGISTRY=0x0e5d473a055b6b7d014af557a13ad9075157fdc19b6d51562a18511afd397727
```

## 1. Create the PackageInfo (`ADMIN`), on each network

Set `NETWORK` to the network, run the setup block again, then:

```sh
RECORD="deployments/${NETWORK}/mvr/package-info.json"
build_tx ADMIN ptb \
  --move-call @mvr/metadata::package_info::new "@${UPGRADE_CAP}" --assign info \
  --move-call @mvr/metadata::display::default '"Upshift Vault"' --assign display \
  --move-call @mvr/metadata::package_info::set_display info display \
  --move-call @mvr/metadata::package_info::set_metadata info '"default"' '"@upshiftfinance/vault"' \
  --move-call @mvr/metadata::package_info::transfer info "@${ADMIN}"
SIGNATURE=$(sign_tx ADMIN)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

`ADMIN` now owns the PackageInfo. Commit the record.

## 2. Register the name (`NAME_OWNER`), on mainnet

Set `NETWORK=mainnet`, run the setup block again, then:

```sh
NFT=0x...                         # the upshiftfinance.sui registration
RECORD="deployments/mainnet/mvr/register.json"
build_tx NAME_OWNER ptb \
  --move-call @mvr/core::move_registry::register "@${MVR_REGISTRY}" "@${NFT}" '"vault"' @0x6 --assign app_cap \
  --transfer-objects "[app_cap]" "@${ADMIN}"
SIGNATURE=$(sign_tx NAME_OWNER)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

The AppCap is now `ADMIN`'s. Commit the record.

## 3. Assign the mainnet package (`ADMIN`), on mainnet

This is permanent: the mainnet PackageInfo of step 1 stays with the name. Set `NETWORK=mainnet` and run the setup block again first; the block reads `APP_CAP` and `MAINNET_INFO` from the records.

```sh
APP_CAP=$(created ::app_record::AppCap deployments/mainnet/mvr/register.json)
MAINNET_INFO=$(created ::package_info::PackageInfo deployments/mainnet/mvr/package-info.json)
RECORD="deployments/mainnet/mvr/assign-package.json"
build_tx ADMIN ptb \
  --move-call @mvr/core::move_registry::assign_package "@${MVR_REGISTRY}" "@${APP_CAP}" "@${MAINNET_INFO}"
SIGNATURE=$(sign_tx ADMIN)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

## 4. Point the name at testnet (`ADMIN`), on mainnet

The testnet entry is the testnet PackageInfo of step 1 and the testnet core package, read from its records. MVR follows the testnet upgrades from there. Set `NETWORK=mainnet` and run the setup block again first; the block reads what it needs from the records.

```sh
APP_CAP=$(created ::app_record::AppCap deployments/mainnet/mvr/register.json)
TESTNET_INFO=$(created ::package_info::PackageInfo deployments/testnet/mvr/package-info.json)
TESTNET_PACKAGE=$(published deployments/testnet/core/publish.json)
RECORD="deployments/mainnet/mvr/set-network.json"
build_tx ADMIN ptb \
  --move-call 0x2::object::id_from_address "@${TESTNET_INFO}" --assign info_id \
  --move-call '0x1::option::some<0x2::object::ID>' info_id --assign some_info \
  --move-call '0x1::option::some<address>' "@${TESTNET_PACKAGE}" --assign some_package \
  --move-call '0x1::option::none<0x2::object::ID>' --assign no_upgrade_cap \
  --move-call @mvr/core::app_info::new some_info some_package no_upgrade_cap --assign app_info \
  --move-call @mvr/core::move_registry::set_network "@${MVR_REGISTRY}" "@${APP_CAP}" '"4c78adac"' app_info
SIGNATURE=$(sign_tx ADMIN)
execute_and_record "${RECORD}" "${SIGNATURE}"
```

`4c78adac` is testnet's chain ID.

## 5. Check

Set `NETWORK` to the network to check, and run the setup block again. The service may need a minute after a registration or an upgrade.

```sh
RESOLVED=$(curl -sf "https://${NETWORK}.mvr.mystenlabs.com/v1/resolution/@upshiftfinance/vault" | jq -er '.package_id')
if [ -z "${RESOLVED}" ]; then echo "MVR has no resolution for the name on ${NETWORK} yet"
elif [ "${RESOLVED}" = "${CORE}" ]; then echo "ok: MVR returns CORE"
else echo "MVR returns ${RESOLVED}, but CORE is ${CORE}"; fi
```

Expect `ok`. After an upgrade, this is the check to run before [retiring earlier versions](upgrade.md#4-retire-earlier-versions-any-address-only-if-the-marker-was-raised) on a network that has PAS vaults.
