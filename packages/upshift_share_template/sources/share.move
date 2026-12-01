// SPDX-License-Identifier: BUSL-1.1

/// Defines a per-vault share type and composable currency creation.
module upshift_share::share;

use sui::{coin::TreasuryCap, coin_registry::{Self, CoinRegistry, MetadataCap}};

/// Template value: set this to the deposit asset's decimals before publishing.
const DECIMALS: u8 = 9;
const SYMBOL: vector<u8> = b"UPSHARE";
const NAME: vector<u8> = b"Upshift Share";
const DESCRIPTION: vector<u8> = b"Upshift vault share currency";
const URL: vector<u8> = b"https://example.com/icon.png";

/// Type used to register this vault's unique share currency.
/// The key ability is required by CoinRegistry's module-bound creation API.
public struct SHARE has key { id: UID }

/// One-use authority to create the share currency.
/// It is created in the init function and transferred to the publisher
/// so that the publisher can only create the share currency once.
/// The ShareCreatorCap is then deleted in the create_share function.
public struct ShareCreatorCap has key, store { id: UID }

/// Create the ShareCreatorCap and transfer it to the publisher.
fun init(ctx: &mut TxContext) {
    transfer::public_transfer(ShareCreatorCap { id: object::new(ctx) }, ctx.sender());
}

/// Once the package is published, this function can be called to create the share currency.
/// It shares the Currency and returns the TreasuryCap and MetadataCap for the share currency.
/// Vault creation reads the shared Currency, so it runs in a later transaction.
public fun create_share(
    cap: ShareCreatorCap,
    registry: &mut CoinRegistry,
    ctx: &mut TxContext,
): (TreasuryCap<SHARE>, MetadataCap<SHARE>) {
    let (currency_initializer, treasury_cap) = coin_registry::new_currency<SHARE>(
        registry,
        DECIMALS,
        SYMBOL.to_string(),
        NAME.to_string(),
        DESCRIPTION.to_string(),
        URL.to_string(),
        ctx,
    );
    // Delete the ShareCreatorCap to give back the object rebate gas to the publisher.
    let ShareCreatorCap { id } = cap;
    id.delete();

    // Finalize the share currency and return the TreasuryCap and MetadataCap.
    let metadata_cap = currency_initializer.finalize(ctx);
    (treasury_cap, metadata_cap)
}

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}
