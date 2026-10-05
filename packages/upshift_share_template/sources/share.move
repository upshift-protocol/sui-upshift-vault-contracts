/// Defines a per-vault share type and composable currency creation.

module upshift_share::share;

use sui::{coin::TreasuryCap, coin_registry::{Self, CoinRegistry, MetadataCap}};

/// Template value: set this to the deposit asset's decimals before publishing.
const DECIMALS: u8 = 9;
const SYMBOL: vector<u8> = b"UPSHARE";
const NAME: vector<u8> = b"Upshift Share";
const DESCRIPTION: vector<u8> = b"Upshift vault share currency";
const URL: vector<u8> = b"";

/// Type used to register this vault's unique share currency.
/// The key ability is required by CoinRegistry's module-bound creation API.
public struct SHARE has key { id: UID }

/// Register the share currency and return both capabilities for PTB composition.
/// Replace the template metadata per vault before publishing.
/// Pending: creation authorization; currently the first caller obtains both caps.
public fun create_share(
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
    let metadata_cap = currency_initializer.finalize(ctx);
    (treasury_cap, metadata_cap)
}
