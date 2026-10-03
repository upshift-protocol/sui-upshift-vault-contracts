/// Defines the per-vault share currency's one-time witness.
/// Its initializer assigns metadata and minting capabilities to the publisher.

module upshift_share::share;

/// One-time witness consumed when creating this vault's unique share currency.
public struct SHARE() has drop;

/// Set metadata per vault; hand TreasuryCap and MetadataCap to the publisher.
/// Pending: publishing authority and capability custody before vault creation.
fun init(_witness: SHARE, _ctx: &mut TxContext) {
    abort
}
