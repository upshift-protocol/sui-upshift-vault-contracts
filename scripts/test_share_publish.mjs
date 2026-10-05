#!/usr/bin/env node
// Publish two Share templates on an isolated network using temporary genesis accounts.
import assert from "node:assert/strict";
import { join } from "node:path";
import { ROOT, copyPackage, created, withLocalNetwork } from "./lib/sui_localnet.mjs";

const GAS_BUDGET = "100000000";

async function verifyShare(client, temporary, label) {
  const packagePath = join(temporary, `share_${label}`);
  await copyPackage(join(ROOT, "packages/upshift_share_template"), packagePath);
  // Genesis uses this CLI's framework, while Move.lock pins a different revision.
  // This skip applies only to the disposable local integration test.
  const published = await client(
    "test-publish", packagePath, "--build-env", "testnet",
    "--pubfile-path", join(temporary, `published_${label}.toml`),
    "--gas-budget", GAS_BUDGET, "--skip-dependency-verification",
  );
  const packageId = published.objectChanges.find((change) => change.type === "published").packageId;
  const shareType = `${packageId}::share::SHARE`;
  const sender = published.transaction.data.sender;
  const creator = created(published, `${packageId}::share::ShareCreatorCap`);
  assert.deepEqual(creator.owner, { AddressOwner: sender });
  const currencyTypes = new Set([
    `0x2::coin::TreasuryCap<${shareType}>`,
    `0x2::coin_registry::MetadataCap<${shareType}>`,
    `0x2::coin_registry::Currency<${shareType}>`,
  ]);
  assert(!published.objectChanges.some((change) => currencyTypes.has(change.objectType)));

  const registered = await client(
    "ptb", "--move-call", `${packageId}::share::create_share`,
    `@${creator.objectId}`, "@0xC", "--assign", "caps",
    "--transfer-objects", "[caps.0, caps.1]", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  const treasury = created(registered, `0x2::coin::TreasuryCap<${shareType}>`);
  const metadata = created(registered, `0x2::coin_registry::MetadataCap<${shareType}>`);
  const currency = created(registered, `0x2::coin_registry::Currency<${shareType}>`);
  assert.deepEqual(treasury.owner, { AddressOwner: sender });
  assert.deepEqual(metadata.owner, { AddressOwner: sender });
  assert("Shared" in currency.owner);
  assert(registered.objectChanges.some(
    (change) => change.type === "deleted" && change.objectId === creator.objectId,
  ));

  const supply = async () => BigInt((await client("object", treasury.objectId)).content.total_supply.value);
  assert.equal(await supply(), 0n);
  const fields = (await client("object", currency.objectId)).content;
  assert.equal(fields.decimals, 9);
  assert.equal(fields.symbol, "UPSHARE");
  assert.equal(fields.name, "Upshift Share");
  assert.equal(fields.description, "Upshift vault share currency");
  assert.equal(fields.icon_url, "https://example.com/icon.png");
  assert.deepEqual(fields.regulated, { "@variant": "Unregulated" });
  assert.deepEqual(fields.supply, { "@variant": "Unknown" });
  assert.equal(fields.treasury_cap_id, treasury.objectId);
  assert.deepEqual(fields.metadata_cap_id, { "@variant": "Claimed", pos0: metadata.objectId });

  const minted = await client(
    "call", "--package", "0x2", "--module", "coin", "--function", "mint_and_transfer",
    "--type-args", shareType, "--args", treasury.objectId, "123", sender,
    "--gas-budget", GAS_BUDGET,
  );
  const coin = created(minted, `0x2::coin::Coin<${shareType}>`);
  assert.deepEqual(coin.owner, { AddressOwner: sender });
  assert.equal(BigInt((await client("object", coin.objectId)).content.balance), 123n);
  assert.equal(await supply(), 123n);
  const burned = await client(
    "call", "--package", "0x2", "--module", "coin", "--function", "burn",
    "--type-args", shareType, "--args", treasury.objectId, coin.objectId,
    "--gas-budget", GAS_BUDGET,
  );
  assert(burned.objectChanges.some(
    (change) => change.type === "deleted" && change.objectId === coin.objectId,
  ));
  assert.equal(await supply(), 0n);
  console.log(`PASS share_${label}: publish, registration, metadata, capabilities, mint/burn`);
  return [shareType, treasury.objectId, metadata.objectId, currency.objectId];
}

await withLocalNetwork("upshift-share-publish-", async ({ client, temporary }) => {
  const first = await verifyShare(client, temporary, "a");
  const second = await verifyShare(client, temporary, "b");
  assert(first.every((value, index) => value !== second[index]));
  console.log("PASS independent Share types and capabilities across publishes");
});
