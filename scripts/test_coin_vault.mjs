#!/usr/bin/env node
// Create a Coin vault on an isolated local Sui network, then deposit, redeem, queue withdrawals,
// move capital to a subaccount and back, charge and collect fees, change the vault's settings,
// bring a withdrawal request forward and hand the vault over to a new Owner.
import assert from "node:assert/strict";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import {
  ROOT, copyPackage, created, emitted, otherAddress, publishedPackage, withLocalNetwork,
} from "./lib/sui_localnet.mjs";

const GAS_BUDGET = "500000000";
const CLOCK = "@0x6";
const COIN_REGISTRY = "@0xC";
const U64_MAX = String(2n ** 64n - 1n);
const INSTANT_FEE_BPS = 50n;
// 100% a year, so that a few seconds on the capital added for the fee steps charge whole units.
const MANAGEMENT_FEE_BPS = 10_000n;
const NEW_MANAGEMENT_FEE_BPS = 5_000n;
// A performance rate above zero needs a recipient, so the vault starts at zero and the Owner
// sets the recipient and then the rate.
const PERFORMANCE_FEE_RATE = 0n;
const MS_PER_DAY = 86_400_000n;
// Long enough that the attempt right after scheduling is still early, short enough to wait out.
const TIMELOCK_DELAY_MS = 10_000n;
const MS_PER_YEAR = 31_536_000_000n;
const DEPOSIT = 1_000_000n;

async function verifyCoinVault({ client, reject, temporary }) {
  const publish = (path, label, ...options) => client(
    "test-publish", path, ...options, "--build-env", "testnet",
    "--pubfile-path", join(temporary, `published_${label}.toml`),
    "--gas-budget", GAS_BUDGET, "--skip-dependency-verification",
  );

  const corePath = join(temporary, "core");
  await copyPackage(join(ROOT, "packages/upshift_vault"), corePath);
  const published = await publish(corePath, "core", "--publish-unpublished-deps");
  const core = publishedPackage(published, "registry");
  const sender = published.transaction.data.sender;
  const registryId = created(published, `${core}::registry::Registry`).objectId;
  await client(
    "ptb", "--move-call", `${core}::registry::auth<${core}::roles::ProtocolAdminRole>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${core}::registry::grant_vault_creator`,
    `@${registryId}`, "authorization", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );

  // Each template publish yields a distinct 9-decimal currency; one serves as the deposit asset.
  const publishCurrency = async (label) => {
    const path = join(temporary, `currency_${label}`);
    await copyPackage(join(ROOT, "packages/upshift_share_template"), path);
    const template = await publish(path, label);
    const packageId = publishedPackage(template, "share");
    const type = `${packageId}::share::SHARE`;
    const creator = created(template, `${packageId}::share::ShareCreatorCap`);
    const registered = await client(
      "ptb", "--move-call", `${packageId}::share::create_share`,
      `@${creator.objectId}`, COIN_REGISTRY, "--assign", "caps",
      "--transfer-objects", "[caps.0, caps.1]", `@${sender}`,
      "--gas-budget", GAS_BUDGET, "--json",
    );
    return {
      type,
      treasury: created(registered, `0x2::coin::TreasuryCap<${type}>`).objectId,
      metadata: created(registered, `0x2::coin_registry::MetadataCap<${type}>`).objectId,
      currency: created(registered, `0x2::coin_registry::Currency<${type}>`).objectId,
    };
  };
  const mint = async (currency, amount) => created(await client(
    "call", "--package", "0x2", "--module", "coin", "--function", "mint_and_transfer",
    "--type-args", currency.type, "--args", currency.treasury, String(amount), sender,
    "--gas-budget", GAS_BUDGET,
  ), `0x2::coin::Coin<${currency.type}>`).objectId;
  const balance = async (coinId) => BigInt((await client("object", coinId)).content.balance);

  const asset = await publishCurrency("asset");
  const share = await publishCurrency("share");
  const types = `<${asset.type},${share.type}>`;

  // Vault creation runs in its own transaction: create_share shares the Currency it registers,
  // and an object shared by a transaction is not available to that transaction's later commands.
  const createVault = (currency) => [
    "ptb",
    "--make-move-vec", `<${core}::fees::Collector>`, "[]", "--assign", "fee_collectors",
    "--make-move-vec", `<${core}::fees::Collector>`, "[]", "--assign", "performance_recipients",
    "--move-call", `${core}::fees::new_params`,
    String(MANAGEMENT_FEE_BPS), String(PERFORMANCE_FEE_RATE), String(INSTANT_FEE_BPS),
    // No watermark window, so a gain can be charged within this run.
    "0", "fee_collectors", "performance_recipients",
    "--assign", "fees",
    "--move-call", `${core}::vault_params::new`,
    `@${sender}`, `vector[@${sender}]`,
    "0", U64_MAX, U64_MAX, U64_MAX, "1000", "500", "false", "vector[]",
    // No cooldown, so a request can be finalized within this run.
    "0", "604800000", String(TIMELOCK_DELAY_MS), "fees",
    "--assign", "params",
    "--move-call", `${core}::registry::auth<${core}::roles::VaultCreatorRole>`,
    `@${registryId}`, "--assign", "authorization",
    "--move-call", `${core}::coin_entry::create_vault_and_share<${asset.type},${currency.type}>`,
    `@${registryId}`, `@${currency.treasury}`, `@${currency.metadata}`,
    `@${asset.currency}`, `@${currency.currency}`, "authorization", "params", CLOCK,
    "--gas-budget", GAS_BUDGET, "--json",
  ];

  const creation = await client(...createVault(share));
  const vaults = creation.objectChanges.filter(
    (change) => change.type === "created" && change.objectType.startsWith(`${core}::vault::Vault<`),
  );
  assert.equal(vaults.length, 1, JSON.stringify(vaults));
  const vaultId = vaults[0].objectId;
  assert("Shared" in vaults[0].owner);
  assert.deepEqual(emitted(creation, core, "VaultCreated"), [
    { vault_id: vaultId, owner: sender, is_pas: false },
  ]);
  const operatorGrants = emitted(creation, core, "RoleGranted");
  assert.equal(operatorGrants.length, 1, JSON.stringify(operatorGrants));
  assert.equal(operatorGrants[0].scope_id, vaultId);
  assert.equal(operatorGrants[0].addr, sender);
  assert(operatorGrants[0].role.endsWith("::roles::OperatorRole"));
  // Both capabilities keep their object IDs as children of the vault.
  const children = (await client("dynamic-field", vaultId)).dynamicFields;
  assert(children.every((child) => child.parent === vaultId), JSON.stringify(children));
  assert.deepEqual(
    children.map((child) => child.childId).sort(),
    [share.treasury, share.metadata].sort(),
  );
  const vault = async () => (await client("object", vaultId)).content;
  const empty = await vault();
  assert.deepEqual(empty.mode, { "@variant": "Coin" });
  assert.equal(empty.roles.owner, sender);
  assert.equal(empty.decimals, 9);
  assert.equal(BigInt(empty.idle), 0n);
  assert.equal(BigInt(empty.fee_state.high_watermark), 1_000_000_000n);
  console.log("PASS Coin vault creation: shared vault, capabilities attached, events");

  const depositOf = (payment) => [
    "ptb", "--move-call", `${core}::coin_entry::deposit${types}`,
    `@${vaultId}`, `@${registryId}`, `@${payment}`, CLOCK, "--assign", "shares",
    "--transfer-objects", "[shares]", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  ];
  const redeemOf = (coin) => [
    "ptb", "--move-call", `${core}::coin_entry::redeem${types}`,
    `@${vaultId}`, `@${registryId}`, `@${coin}`, "--assign", "assets",
    "--transfer-objects", "[assets]", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  ];

  const deposited = await client(...depositOf(await mint(asset, DEPOSIT)));
  const shares = created(deposited, `0x2::coin::Coin<${share.type}>`).objectId;
  assert.equal(await balance(shares), DEPOSIT);
  assert.deepEqual(emitted(deposited, core, "Deposited"), [{
    vault_id: vaultId, payer: sender, receiver: sender,
    assets: String(DEPOSIT), shares: String(DEPOSIT),
    total_assets: String(DEPOSIT), total_supply: String(DEPOSIT),
  }]);
  assert.equal(BigInt((await vault()).idle), DEPOSIT);
  console.log("PASS Coin deposit: shares minted at par to the sender");

  // The instant fee rounds up; it stays in the vault as collectable fees.
  const fee = (DEPOSIT * INSTANT_FEE_BPS + 9_999n) / 10_000n;
  const redeemed = await client(...redeemOf(shares));
  const assets = created(redeemed, `0x2::coin::Coin<${asset.type}>`).objectId;
  assert.equal(await balance(assets), DEPOSIT - fee);
  assert.deepEqual(emitted(redeemed, core, "Redeemed"), [{
    vault_id: vaultId, holder: sender, recipient: sender,
    shares: String(DEPOSIT), gross_assets: String(DEPOSIT),
    net_assets: String(DEPOSIT - fee), fee: String(fee),
    total_assets: "0", total_supply: "0",
  }]);
  const drained = await vault();
  assert.equal(BigInt(drained.idle), fee);
  assert.equal(BigInt(drained.total_collectable_fees), fee);
  // 50 bps of 333,333 is 1,666.665: the fee is 1,667, not 1,666.
  const oddShares = created(
    await client(...depositOf(await mint(asset, 333_333n))), `0x2::coin::Coin<${share.type}>`,
  ).objectId;
  const [oddRedemption] = emitted(await client(...redeemOf(oddShares)), core, "Redeemed");
  assert.equal(oddRedemption.gross_assets, "333333");
  assert.equal(oddRedemption.fee, "1667");
  assert.equal(oddRedemption.net_assets, "331666");
  assert.equal(BigInt((await vault()).total_collectable_fees), fee + 1_667n);
  console.log("PASS Coin instant redemption: shares burned, net assets paid, fee rounded up and retained");

  // Owner and Operator calls take authorization issued earlier in the same transaction.
  const withAuth = (role, name, ...args) => [
    "ptb", "--move-call",
    `${core}::vault::auth<${asset.type},${share.type},${core}::roles::${role}>`,
    `@${vaultId}`, `@${registryId}`, "--assign", "authorization",
    "--move-call", `${core}::vault::${name}${types}`, `@${vaultId}`, `@${registryId}`, ...args,
    "--gas-budget", GAS_BUDGET, "--json",
  ];
  const ownerCall = (name, ...args) => withAuth("OwnerRole", name, "authorization", ...args);
  const asOwner = (name, ...args) => client(...ownerCall(name, ...args));

  // The Owner attaches the queue. From then on withdrawals go through requests.
  assert.equal(emitted(await asOwner("attach_withdrawal_queue"), core, "QueueAttached").length, 1);
  const queued = created(
    await client(...depositOf(await mint(asset, DEPOSIT))), `0x2::coin::Coin<${share.type}>`,
  ).objectId;
  await reject("vault::EQueueAttached", ...redeemOf(queued));

  // The payout address is neither the request owner nor the address that finalizes.
  const payout = `0x${"0".repeat(61)}b0b`;
  const request = async (requestId, amount) => {
    const requested = await client(
      "ptb", "--split-coins", `@${queued}`, `[${amount}]`, "--assign", "part",
      "--move-call", `${core}::coin_entry::request_withdrawal${types}`,
      `@${vaultId}`, `@${registryId}`, "part", String(requestId), `@${payout}`, "none", CLOCK,
      "--assign", "request",
      "--move-call", `${core}::withdrawal::share<${share.type}>`, "request",
      "--gas-budget", GAS_BUDGET, "--json",
    );
    const object = created(requested, `${core}::withdrawal::WithdrawalRequest<${share.type}>`);
    assert("Shared" in object.owner);
    const events = emitted(requested, core, "WithdrawalRequested");
    assert.equal(events.length, 1, JSON.stringify(events));
    assert.equal(events[0].request_id, object.objectId);
    assert.equal(events[0].owner_request_id, String(requestId));
    assert.equal(events[0].owner, sender);
    assert.equal(events[0].payout, payout);
    assert.equal(events[0].finalizer, null);
    assert.equal(events[0].shares, String(amount));
    return object.objectId;
  };
  const first = await request(1, 400_000n);
  const second = await request(2, 250_000n);
  const pending = await vault();
  assert.equal(BigInt(pending.pending_requests), 2n);
  assert.equal(BigInt(pending.pending_shares), 650_000n);
  console.log("PASS Withdrawal queue: attach turns instant redemption off, requests escrow shares");

  // Anyone may finalize a request that names no finalizer; use an address with no role.
  const outsider = await otherAddress(client, sender);
  const finalizeOf = (requestId) => [
    "call", "--package", core, "--module", "vault", "--function", "finalize_withdrawal",
    "--type-args", asset.type, share.type,
    "--args", vaultId, registryId, requestId, "0x6",
    "--sender", outsider, "--gas-budget", GAS_BUDGET,
  ];
  assert.equal(emitted(await asOwner("pause"), core, "Paused").length, 1);
  await reject("vault::EPaused", ...depositOf(await mint(asset, DEPOSIT)));
  await reject("vault::EPaused", ...finalizeOf(first));
  assert.equal(emitted(await asOwner("unpause"), core, "Unpaused").length, 1);
  console.log("PASS Pause: deposits and finalization rejected until the Owner unpauses");

  // The request survived the rejected attempt. The price is par, so 400,000 shares pay 400,000.
  const finalized = await client(...finalizeOf(first));
  assert.equal(finalized.transaction.data.sender, outsider);
  assert.deepEqual(emitted(finalized, core, "WithdrawalFinalized"), [{
    vault_id: vaultId, request_id: first, owner: sender, payout,
    shares: "400000", assets: "400000", total_assets: "600000", total_supply: "600000",
  }]);
  // The payout arrives in the address balance; no Coin object is created.
  assert.deepEqual(
    finalized.balanceChanges
      .filter((change) => change.coinType === asset.type)
      .map((change) => [change.owner.AddressOwner, change.amount]),
    [[payout, "400000"]],
  );
  assert(!finalized.objectChanges.some((change) => change.type === "created"));
  const [held] = (await client("balance", payout))[0];
  assert.equal(held.balance.coinType, asset.type);
  assert.equal(held.balance.addressBalance, "400000");
  assert.deepEqual(held.coins, []);

  const cancelled = await client(
    "ptb", "--move-call", `${core}::coin_entry::cancel_withdrawal${types}`,
    `@${vaultId}`, `@${registryId}`, `@${second}`, "--assign", "returned",
    "--transfer-objects", "[returned]", `@${sender}`,
    "--gas-budget", GAS_BUDGET, "--json",
  );
  const returned = created(cancelled, `0x2::coin::Coin<${share.type}>`).objectId;
  assert.equal(await balance(returned), 250_000n);
  assert.deepEqual(emitted(cancelled, core, "WithdrawalCancelled"), [{
    vault_id: vaultId, request_id: second, owner: sender,
    shares: "250000", total_assets: "600000", total_supply: "600000",
  }]);
  const settled = await vault();
  assert.equal(BigInt(settled.pending_requests), 0n);
  assert.equal(BigInt(settled.pending_shares), 0n);
  console.log("PASS Queued withdrawal: a third party finalizes to the payout, the owner cancels");

  // The sender holds both roles; the subaccount is an address that holds none.
  const subaccount = `0x${"0".repeat(61)}5ab`;
  const deployOf = (amount) => withAuth(
    "OperatorRole", "operator_withdraw", "authorization", `@${subaccount}`, String(amount),
  );
  const reportOf = (value) => withAuth(
    "OperatorRole", "operator_update_aum", "authorization", String(value), CLOCK,
  );
  const returnOf = (payment) => withAuth(
    "OperatorRole", "operator_deposit", `@${payment}`, "authorization",
  );
  await reject("vault::ESubaccountNotRegistered", ...deployOf(500_000n));
  assert.deepEqual(
    emitted(await asOwner("register_subaccount", `@${subaccount}`), core, "SubaccountRegistered"),
    [{ vault_id: vaultId, subaccount }],
  );
  // Idle is 606,667: the unredeemed 600,000 and the 6,667 of fees. Deploying leaves the price alone.
  const deployed = await client(...deployOf(500_000n));
  assert.deepEqual(emitted(deployed, core, "OperatorWithdrew"), [{
    vault_id: vaultId, subaccount, assets: "500000",
    deployed_aum: "500000", total_assets: "600000", total_supply: "600000",
  }]);
  // The capital arrives in the subaccount's address balance; no Coin object is created.
  assert.deepEqual(
    deployed.balanceChanges
      .filter((change) => change.coinType === asset.type)
      .map((change) => [change.owner.AddressOwner, change.amount]),
    [[subaccount, "500000"]],
  );
  assert(!deployed.objectChanges.some((change) => change.type === "created"));
  const [sent] = (await client("balance", subaccount))[0];
  assert.equal(sent.balance.addressBalance, "500000");
  assert.equal(BigInt((await vault()).idle), 106_667n);
  console.log("PASS Deployment: the Operator sends idle capital to a registered subaccount");

  // A gain is returned only after it is reported, and a report is bounded at +10%.
  const proceeds = await mint(asset, 550_000n);
  await reject("vault::EReturnExceedsDeployedAum", ...returnOf(proceeds));
  await reject("aum_limits::EChangeAboveLimit", ...reportOf(550_001n));
  assert.deepEqual(emitted(await client(...reportOf(550_000n)), core, "AumUpdated"), [{
    vault_id: vaultId, previous_deployed_aum: "500000", new_deployed_aum: "550000",
    total_assets: "650000", total_supply: "600000",
  }]);
  console.log("PASS AUM report: a gain within the bound raises total assets");

  // The Owner deregisters the subaccount while its capital is still out. A return names none.
  assert.deepEqual(
    emitted(await asOwner("deregister_subaccount", `@${subaccount}`), core, "SubaccountDeregistered"),
    [{ vault_id: vaultId, subaccount }],
  );
  assert.equal(BigInt((await vault()).subaccount_count), 0n);
  assert.deepEqual(emitted(await client(...returnOf(proceeds)), core, "OperatorDeposited"), [{
    vault_id: vaultId, assets: "550000",
    deployed_aum: "0", total_assets: "650000", total_supply: "600000",
  }]);
  const recalled = await vault();
  assert.equal(BigInt(recalled.idle), 656_667n);
  assert.equal(BigInt(recalled.deployed_aum), 0n);
  console.log("PASS Capital return: the Owner deregisters the subaccount, then the Operator returns the capital");

  // Fee recipients are addresses that hold no role. Fees arrive in their address balances.
  const [collector, otherCollector, smallCollector, performanceRecipient] =
    ["c01", "c02", "c03", "fee"].map((suffix) => `0x${"0".repeat(61)}${suffix}`);
  const assetReceipts = (transaction) => transaction.balanceChanges
    .filter((change) => change.coinType === asset.type)
    .map((change) => [change.owner.AddressOwner, change.amount])
    .sort();
  const addressBalance = async (address) => {
    const [held] = (await client("balance", address))[0];
    assert.equal(held.balance.coinType, asset.type);
    return held.balance.addressBalance;
  };
  // Build a recipient list and pass it to an Owner call in the same transaction.
  const recipientsCall = (name, recipients) => [
    "ptb",
    ...recipients.flatMap(([address, pct], index) => [
      "--move-call", `${core}::fees::collector`, `@${address}`, String(pct),
      "--assign", `recipient_${index}`,
    ]),
    "--make-move-vec", `<${core}::fees::Collector>`,
    `[${recipients.map((_, index) => `recipient_${index}`).join(", ")}]`, "--assign", "recipients",
    "--move-call",
    `${core}::vault::auth<${asset.type},${share.type},${core}::roles::OwnerRole>`,
    `@${vaultId}`, `@${registryId}`, "--assign", "authorization",
    "--move-call", `${core}::vault::${name}${types}`,
    `@${vaultId}`, `@${registryId}`, "authorization", "recipients",
    "--gas-budget", GAS_BUDGET, "--json",
  ];
  const configUpdated = (transaction) => emitted(transaction, core, "ConfigUpdated");
  await reject(
    "vault::EInvalidFeeRecipient",
    ...recipientsCall("update_fee_collectors", [[vaultId, 1_000_000n]]),
  );
  assert.deepEqual(
    configUpdated(await client(...recipientsCall(
      "update_fee_collectors",
      [[collector, 333_333n], [otherCollector, 666_666n], [smallCollector, 1n]],
    ))),
    [{ vault_id: vaultId, action: "update_fee_collectors" }],
  );
  assert.deepEqual(
    configUpdated(await client(...recipientsCall(
      "update_performance_fee_collectors", [[performanceRecipient, 1_000_000n]],
    ))),
    [{ vault_id: vaultId, action: "update_performance_fee_collectors" }],
  );
  assert.deepEqual(configUpdated(await asOwner("update_performance_fee", "250000")), [
    { vault_id: vaultId, action: "update_performance_fee" },
  ]);
  assert.deepEqual(configUpdated(await asOwner("update_performance_fee", "250000")), []);
  console.log("PASS Fee settings: the Owner sets both recipient lists and the performance rate");

  // Charging and collecting take no authorization; an address with no role calls them.
  const outsiderCall = (name, ...args) => [
    "call", "--package", core, "--module", "vault", "--function", name,
    "--type-args", asset.type, share.type, "--args", vaultId, registryId, ...args,
    "--sender", outsider, "--gas-budget", GAS_BUDGET,
  ];
  // The pool holds 6,667 of instant fees. The two large shares round down to 2,222 and 4,444,
  // the one-millionth share rounds to nothing, and one unit stays in the pool.
  const collected = await client(...outsiderCall("collect_fees"));
  assert.equal(collected.transaction.data.sender, outsider);
  assert.deepEqual(emitted(collected, core, "FeesCollected"), [{
    vault_id: vaultId, paid: "6666", remaining: "1",
    total_assets: "650000", total_supply: "600000",
  }]);
  assert.deepEqual(assetReceipts(collected), [[collector, "2222"], [otherCollector, "4444"]]);
  assert.equal(await addressBalance(collector), "2222");
  assert.equal(await addressBalance(otherCollector), "4444");
  assert.equal(BigInt((await vault()).idle), 650_001n);
  console.log("PASS Fee collection: anyone pays the pool to the collectors' address balances");

  // Total assets of 650,000 on 600,000 shares are 50,000 above the par watermark; 25% is 12,500.
  const charged = await client(...outsiderCall("charge_performance_fees", "0x6"));
  const performance = emitted(charged, core, "PerformanceFeeCharged");
  assert.equal(performance.length, 1, JSON.stringify(performance));
  assert.equal(performance[0].fee, "12500");
  // The watermark becomes the price before the fee: 650,000 / 600,000.
  assert.equal(performance[0].high_watermark, "1083333333");
  assert.equal(performance[0].total_assets, "637500");
  assert.deepEqual(assetReceipts(charged), [[performanceRecipient, "12500"]]);
  assert.equal(await addressBalance(performanceRecipient), "12500");
  await reject("fees::ENoGainAboveWatermark", ...outsiderCall("charge_performance_fees", "0x6"));
  console.log("PASS Performance fee: anyone charges a gain once and the recipient is paid from idle");

  // A few seconds of management fee on the amounts so far is below one unit, so add capital.
  await client(...depositOf(await mint(asset, 10n ** 15n)));
  const scheduleOf = (rate) => ownerCall("schedule_management_fee_change", String(rate), CLOCK);
  const executeCall = ownerCall("execute_management_fee_change", CLOCK);
  const changeOf = (transaction, name) => {
    const events = emitted(transaction, core, name);
    assert.equal(events.length, 1, JSON.stringify(events));
    assert.equal(events[0].vault_id, vaultId);
    assert.equal(events[0].action, "management_fee");
    return events[0];
  };
  assert.equal(changeOf(await client(...scheduleOf(7_000n)), "ChangeScheduled").value, "7000");
  assert.equal(
    changeOf(await asOwner("cancel_management_fee_change"), "ChangeCancelled").value, "7000",
  );
  await reject("timelock::ENotScheduled", ...executeCall);

  const scheduled = changeOf(
    await client(...scheduleOf(NEW_MANAGEMENT_FEE_BPS)), "ChangeScheduled",
  );
  assert.equal(scheduled.value, String(NEW_MANAGEMENT_FEE_BPS));
  // The change stays executable for 14 days from its ready time.
  assert.equal(BigInt(scheduled.expires_at_ms), BigInt(scheduled.ready_at_ms) + 14n * MS_PER_DAY);
  await reject("timelock::ENotReady", ...executeCall);
  // Wait for the network clock to pass the ready time, with a margin for its granularity.
  await delay(Math.max(0, Number(scheduled.ready_at_ms) - Date.now()) + 3_000);

  const netAssets = (state) =>
    BigInt(state.idle) + BigInt(state.deployed_aum) - BigInt(state.total_collectable_fees);
  // A charge adds what the last one left below one unit, then rounds down again.
  const managementFee = (state, rate, to) =>
    (netAssets(state) * rate * (BigInt(to) - BigInt(state.fee_state.fees_timestamp_ms))
      + BigInt(state.fee_state.management_fee_remainder)) / (MS_PER_YEAR * 10_000n);
  const charge = (transaction) => {
    const events = emitted(transaction, core, "ManagementFeeCharged");
    assert.equal(events.length, 1, JSON.stringify(events));
    return events[0];
  };
  // Execution first charges the time since creation at the old rate.
  const before = await vault();
  const executed = await client(...executeCall);
  const accrued = charge(executed);
  assert(BigInt(accrued.fee) > 0n);
  assert.equal(BigInt(accrued.fee), managementFee(before, MANAGEMENT_FEE_BPS, accrued.charged_at_ms));
  const change = changeOf(executed, "ChangeExecuted");
  assert.equal(change.previous, String(MANAGEMENT_FEE_BPS));
  assert.equal(change.value, String(NEW_MANAGEMENT_FEE_BPS));
  const changed = await vault();
  assert.equal(changed.fee_state.management_fee_bps, String(NEW_MANAGEMENT_FEE_BPS));
  assert.equal(
    BigInt(changed.total_collectable_fees),
    BigInt(before.total_collectable_fees) + BigInt(accrued.fee),
  );

  // From then on anyone charges at the new rate, on assets net of the fees already charged.
  await delay(2_000);
  const later = charge(await client(...outsiderCall("charge_management_fee", "0x6")));
  assert(BigInt(later.fee) > 0n);
  // The charge at execution moved the accrual time to that moment.
  assert.equal(changed.fee_state.fees_timestamp_ms, accrued.charged_at_ms);
  assert.equal(BigInt(later.fee), managementFee(changed, NEW_MANAGEMENT_FEE_BPS, later.charged_at_ms));
  assert.equal(
    BigInt((await vault()).total_collectable_fees),
    BigInt(changed.total_collectable_fees) + BigInt(later.fee),
  );
  console.log("PASS Management fee: a rate change waits for its delay and charges the old rate first");

  // The Owner manages the Operators: a second address gets the role and loses it again.
  const operatorAuthOf = (address) => [
    "call", "--package", core, "--module", "vault", "--function", "auth",
    "--type-args", asset.type, share.type, `${core}::roles::OperatorRole`,
    "--args", vaultId, registryId, "--sender", address, "--gas-budget", GAS_BUDGET,
  ];
  await reject("auth::ENotAuthorized", ...operatorAuthOf(outsider));
  const granted = emitted(await asOwner("grant_operator", `@${outsider}`), core, "RoleGranted");
  assert.equal(granted.length, 1, JSON.stringify(granted));
  assert.equal(granted[0].scope_id, vaultId);
  assert.equal(granted[0].addr, outsider);
  await client(...operatorAuthOf(outsider));
  // Granting the role again changes nothing.
  assert.equal(
    emitted(await asOwner("grant_operator", `@${outsider}`), core, "RoleGranted").length, 0,
  );
  const revoked = emitted(await asOwner("revoke_operator", `@${outsider}`), core, "RoleRevoked");
  assert.equal(revoked.length, 1, JSON.stringify(revoked));
  assert.equal(revoked[0].addr, outsider);
  await reject("auth::ENotAuthorized", ...operatorAuthOf(outsider));
  console.log("PASS Operator management: the Owner grants the role to an address and revokes it");

  // A per-transaction cap of zero is refused. A lowered cap and a raised minimum apply at once.
  const updated = (action) => [{ vault_id: vaultId, action }];
  await reject(
    "vault::EZeroTransactionLimit", ...ownerCall("update_limits", U64_MAX, "0", U64_MAX),
  );
  assert.deepEqual(
    configUpdated(await asOwner("update_limits", U64_MAX, "500000", U64_MAX)),
    updated("update_limits"),
  );
  await reject("vault::EAboveMaxDeposit", ...depositOf(await mint(asset, 500_001n)));
  assert.deepEqual(
    configUpdated(await asOwner("set_min_deposit", "1000")), updated("set_min_deposit"),
  );
  await reject("vault::EBelowMinDeposit", ...depositOf(await mint(asset, 999n)));
  const limited = await vault();
  assert.equal(limited.max_deposit_amount, "500000");
  assert.equal(limited.min_deposit, "1000");
  await asOwner("update_limits", U64_MAX, U64_MAX, U64_MAX);
  await asOwner("set_min_deposit", "0");
  console.log("PASS Limits: the Owner changes the caps and the minimum deposit");

  // A cooldown set now applies to the next request. The Operator brings that request forward,
  // and anyone can then finalize it.
  assert.deepEqual(
    configUpdated(await asOwner("set_cooldown", "3600000")), updated("set_cooldown"),
  );
  assert.deepEqual(
    configUpdated(await asOwner("set_fulfillment_window", "86400000")),
    updated("set_fulfillment_window"),
  );
  const third = await request(3, 100_000n);
  await reject("vault::ENotEligibleYet", ...finalizeOf(third));
  const expedited = emitted(await client(...withAuth(
    "OperatorRole", "operator_expedite_withdrawal", "authorization", `@${third}`, CLOCK,
  )), core, "WithdrawalExpedited");
  assert.equal(expedited.length, 1, JSON.stringify(expedited));
  assert.equal(expedited[0].vault_id, vaultId);
  assert.equal(expedited[0].request_id, third);
  assert.equal(expedited[0].owner, sender);
  assert(BigInt(expedited[0].eligible_at_ms) < BigInt(expedited[0].previous_eligible_at_ms));
  const early = emitted(await client(...finalizeOf(third)), core, "WithdrawalFinalized");
  assert.equal(early.length, 1, JSON.stringify(early));
  assert.equal(early[0].request_id, third);
  console.log("PASS Expedition: the Operator brings a request forward and it is finalized early");

  // The Owner renames the share. The vault holds the MetadataCap, so nobody else can.
  assert.deepEqual(configUpdated(await client(...withAuth(
    "OwnerRole", "update_metadata", `@${share.currency}`, "authorization",
    '"Vault Share"', '"Receipt for deposits"', '"https://example.com/share.png"',
  ))), updated("update_metadata"));
  const renamed = (await client("object", share.currency)).content;
  assert.equal(renamed.name, "Vault Share");
  assert.equal(renamed.description, "Receipt for deposits");
  assert.equal(renamed.icon_url, "https://example.com/share.png");
  assert.equal(renamed.decimals, 9);
  console.log("PASS Metadata: the Owner updates the share's name, description and icon");

  // The handover comes last, because the steps above need the first Owner.
  const nominated = emitted(
    await asOwner("nominate_owner", `@${outsider}`, CLOCK), core, "OwnerNominated",
  );
  assert.equal(nominated.length, 1, JSON.stringify(nominated));
  assert.equal(nominated[0].nominee, outsider);
  assert.equal((await vault()).roles.owner, sender);
  const accepted = await client(...outsiderCall("accept_owner", "0x6"));
  assert.deepEqual(emitted(accepted, core, "OwnerAccepted"), [
    { vault_id: vaultId, previous_owner: sender, new_owner: outsider },
  ]);
  assert.equal((await vault()).roles.owner, outsider);
  await reject("auth::ENotAuthorized", ...ownerCall("pause"));
  console.log("PASS Owner handover: the nominee accepts and the previous Owner is locked out");

  // Capabilities sit with their holder between create_share and vault creation.
  // Shares minted in that gap make creation abort.
  const preminted = await publishCurrency("preminted");
  await mint(preminted, 1n);
  await reject("vault::ENonzeroShareSupply", ...createVault(preminted));
  console.log("PASS Coin vault creation rejects a share currency with supply already minted");
}

await withLocalNetwork("upshift-coin-vault-", verifyCoinVault);
