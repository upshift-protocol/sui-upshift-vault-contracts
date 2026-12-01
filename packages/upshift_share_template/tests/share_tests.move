#[test_only]
module upshift_share::share_tests;

use std::unit_test::assert_eq;
use sui::{
    coin::TreasuryCap,
    coin_registry::{Self, CoinRegistry, Currency, MetadataCap, ECurrencyAlreadyExists},
    test_scenario as ts
};
use upshift_share::share::{Self, SHARE, ShareCreatorCap};

#[test]
fun creation_shares_currency_and_returns_caps_with_metadata_and_zero_supply() {
    let mut scenario = ts::begin(@0x0);
    let registry = coin_registry::create_coin_data_registry_for_testing(scenario.ctx());
    registry.share_for_testing();
    scenario.next_tx(@0xA);
    share::init_for_testing(scenario.ctx());
    scenario.next_tx(@0xB);
    assert!(!scenario.has_most_recent_for_sender<ShareCreatorCap>());
    assert!(!scenario.has_most_recent_for_sender<TreasuryCap<SHARE>>());
    assert!(!scenario.has_most_recent_for_sender<MetadataCap<SHARE>>());
    assert!(!ts::has_most_recent_shared<Currency<SHARE>>());

    scenario.next_tx(@0xA);
    let mut registry = scenario.take_shared<CoinRegistry>();
    let share_creator_cap = scenario.take_from_sender<ShareCreatorCap>();
    let (treasury_cap, metadata_cap) = share::create_share(
        share_creator_cap,
        &mut registry,
        scenario.ctx(),
    );
    transfer::public_transfer(treasury_cap, @0xA);
    transfer::public_transfer(metadata_cap, @0xA);
    ts::return_shared(registry);

    scenario.next_tx(@0xA);
    assert!(!scenario.has_most_recent_for_sender<ShareCreatorCap>());
    let mut treasury_cap = scenario.take_from_sender<TreasuryCap<SHARE>>();
    let metadata_cap = scenario.take_from_sender<MetadataCap<SHARE>>();
    let currency = scenario.take_shared<Currency<SHARE>>();
    assert_eq!(currency.decimals(), 9);
    assert_eq!(currency.symbol(), "UPSHARE");
    assert_eq!(currency.name(), "Upshift Share");
    assert_eq!(currency.description(), "Upshift vault share currency");
    assert_eq!(currency.icon_url(), "https://example.com/icon.png");
    assert!(!currency.is_regulated());
    assert!(!currency.is_supply_fixed());
    assert!(!currency.is_supply_burn_only());
    assert_eq!(currency.treasury_cap_id(), option::some(object::id(&treasury_cap)));
    assert_eq!(currency.metadata_cap_id(), option::some(object::id(&metadata_cap)));
    assert_eq!(treasury_cap.total_supply(), 0);
    let shares = treasury_cap.mint(123, scenario.ctx());
    assert_eq!(shares.value(), 123);
    assert_eq!(treasury_cap.total_supply(), 123);
    assert_eq!(treasury_cap.burn(shares), 123);
    assert_eq!(treasury_cap.total_supply(), 0);
    scenario.return_to_sender(treasury_cap);
    scenario.return_to_sender(metadata_cap);
    ts::return_shared(currency);
    scenario.end();
}

#[test, expected_failure(abort_code = ECurrencyAlreadyExists, location = coin_registry)]
fun registry_rejects_duplicate_share_currency() {
    let mut scenario = ts::begin(@0x0);
    let registry = coin_registry::create_coin_data_registry_for_testing(scenario.ctx());
    registry.share_for_testing();
    scenario.next_tx(@0xA);
    // Issue two test-only caps to check the registry's independent uniqueness guard.
    // Production init issues one cap, which create_share consumes.
    share::init_for_testing(scenario.ctx());
    share::init_for_testing(scenario.ctx());
    scenario.next_tx(@0xA);
    let mut registry = scenario.take_shared<CoinRegistry>();
    let creator_cap = scenario.take_from_sender<ShareCreatorCap>();
    let (treasury_cap, metadata_cap) = share::create_share(
        creator_cap,
        &mut registry,
        scenario.ctx(),
    );
    transfer::public_transfer(treasury_cap, @0xA);
    transfer::public_transfer(metadata_cap, @0xA);
    ts::return_shared(registry);

    scenario.next_tx(@0xA);
    let creator_cap = scenario.take_from_sender<ShareCreatorCap>();
    let mut registry = scenario.take_shared<CoinRegistry>();
    let (_treasury_cap, _metadata_cap) = share::create_share(
        creator_cap,
        &mut registry,
        scenario.ctx(),
    );
    abort
}
