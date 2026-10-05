#[test_only]
module upshift_share::share_tests;

use std::unit_test::assert_eq;
use sui::{coin::TreasuryCap, coin_registry::{Self, CoinRegistry, Currency, MetadataCap}, object, test_scenario};
use upshift_share::share::{Self, SHARE};

#[test]
fun creation_shares_currency_and_returns_caps_with_metadata_and_zero_supply() {
    let mut scenario = test_scenario::begin(@0x0);
    let registry = coin_registry::create_coin_data_registry_for_testing(scenario.ctx());
    registry.share_for_testing();
    scenario.next_tx(@0xB);
    assert!(!scenario.has_most_recent_for_sender<TreasuryCap<SHARE>>());
    assert!(!scenario.has_most_recent_for_sender<MetadataCap<SHARE>>());
    assert!(!test_scenario::has_most_recent_shared<Currency<SHARE>>());

    scenario.next_tx(@0xA);
    let mut registry = scenario.take_shared<CoinRegistry>();
    let (treasury_cap, metadata_cap) = share::create_share(&mut registry, scenario.ctx());
    transfer::public_transfer(treasury_cap, @0xA);
    transfer::public_transfer(metadata_cap, @0xA);
    test_scenario::return_shared(registry);

    scenario.next_tx(@0xA);
    let mut treasury_cap = scenario.take_from_sender<TreasuryCap<SHARE>>();
    let metadata_cap = scenario.take_from_sender<MetadataCap<SHARE>>();
    let currency = scenario.take_shared<Currency<SHARE>>();
    assert_eq!(currency.decimals(), 9);
    assert_eq!(currency.symbol(), "UPSHARE");
    assert_eq!(currency.name(), "Upshift Share");
    assert_eq!(currency.description(), "Upshift vault share currency");
    assert_eq!(currency.icon_url(), "");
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
    test_scenario::return_shared(currency);
    scenario.end();
}

#[test, expected_failure(abort_code = coin_registry::ECurrencyAlreadyExists, location = coin_registry)]
fun registry_rejects_duplicate_share_currency() {
    let mut scenario = test_scenario::begin(@0x0);
    let registry = coin_registry::create_coin_data_registry_for_testing(scenario.ctx());
    registry.share_for_testing();
    scenario.next_tx(@0xA);
    let mut registry = scenario.take_shared<CoinRegistry>();
    let (treasury_cap, metadata_cap) = share::create_share(&mut registry, scenario.ctx());
    transfer::public_transfer(treasury_cap, @0xA);
    transfer::public_transfer(metadata_cap, @0xA);
    test_scenario::return_shared(registry);

    scenario.next_tx(@0xA);
    let mut registry = scenario.take_shared<CoinRegistry>();
    let (_treasury_cap, _metadata_cap) = share::create_share(&mut registry, scenario.ctx());
    abort
}
