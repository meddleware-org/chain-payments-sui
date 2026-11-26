// Unit tests for `chain_payments::chain_payments` (47 tests), run with `sui move test --build-env testnet`; CI also requires 100 % module coverage.
//
// Layout: a `setup` that creates the merchant first (its object id is the one the shared quote vectors were signed for, `tests/vectors.move`), then the
// payment tests (exact amounts, change, the fee split, replay, expiry, signature, minimums, ledger limits, identifiers), the governance tests (recipient delay,
// key rotation, limits, pause, caps, versions), nonce pruning, the platform fee and the negative vectors. Every abort is asserted by its named constant.
#[test_only]
/// Unit tests of the payment contract.
module chain_payments::chain_payments_tests;

use chain_payments::chain_payments::{Self, Merchant, MerchantCap, PlatformConfig, PlatformAdminCap};
use chain_payments::vectors;
use sui::clock::{Self, Clock};
use sui::coin::{Self, Coin};
use sui::sui::SUI;
use sui::test_scenario::{Self as ts, Scenario};

/// The merchant creator and `MerchantCap` holder, and (as the publisher in `init`) the platform treasury and `PlatformAdminCap` holder.
const OWNER: address = @0xA;
/// The merchant's recipient at creation.
const RECIPIENT: address = @0xB;
/// The account that pays quotes.
const PAYER: address = @0xC;
/// A second account: a gift payer, or a proposed new recipient.
const FRIEND: address = @0xD;
/// One average month in milliseconds (365.25 / 12 days), the period the vectors were signed with.
const MONTH_MS: u64 = 2_629_800_000;

/// A coin type the merchant does not accept.
public struct OTHER has drop {}

/// Creates the merchant (the first object of 0xA: the id the vectors were signed for), accepts SUI at 1000 per unit, then runs `init` (so the platform config exists) and sets the clock to 1000 ms.
fun setup(): (Scenario, Clock) {
    let mut s = ts::begin(OWNER);
    let cap = chain_payments::create_merchant(RECIPIENT, vectors::public_key(), 12, 24 * MONTH_MS, s.ctx());
    transfer::public_transfer(cap, OWNER);
    s.next_tx(OWNER);
    {
        let cap = s.take_from_sender<MerchantCap>();
        let mut m = s.take_shared<Merchant>();
        chain_payments::set_accepted<SUI>(&cap, &mut m, 1000);
        ts::return_shared(m);
        s.return_to_sender(cap);
        // After the merchant: its id is the one the vectors were signed for.
        chain_payments::init_for_testing(s.ctx());
    };
    let mut clock = clock::create_for_testing(s.ctx());
    clock.set_for_testing(1000);
    (s, clock)
}

/// A SUI coin of the given value, minted for the test.
fun coin(s: &mut Scenario, value: u64): Coin<SUI> {
    coin::mint_for_testing<SUI>(value, s.ctx())
}

/// Pays the `basic` vector (5000 for 2 units, reference `acct1`, nonce `n1`) with a coin of `value`, taking the shared merchant and platform config.
fun pay_basic(s: &mut Scenario, clock: &Clock, value: u64) {
    let c = coin(s, value);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, clock, s.ctx());
    ts::return_shared(m);
    ts::return_shared(cfg);
}

#[test]
/// `quote_message` produces, byte for byte, the messages the Chain Payments service signs (the four shared positive vectors).
fun message_matches_the_vectors() {
    let (s, clock) = setup();
    let msg = chain_payments::quote_message(
        object::id_from_address(@0x034401905bebdf8c04f3cd5f04f442a39372c8dc321c29edfb4f9cb30b23ab96),
        b"s1",
        std::type_name::with_defining_ids<SUI>().into_string(),
        5000, 2, MONTH_MS, b"acct1", 61_000, b"n1",
    );
    assert!(msg == vectors::basic_message());
    // Every shared vector, not only the first: the service signs each of these byte strings.
    let merchant = object::id_from_address(@0x034401905bebdf8c04f3cd5f04f442a39372c8dc321c29edfb4f9cb30b23ab96);
    let sui = std::type_name::with_defining_ids<SUI>().into_string();
    assert!(chain_payments::quote_message(merchant, b"s2", sui, 2500, 1, MONTH_MS, b"acct1", 61_000, b"n2") == vectors::second_message());
    assert!(chain_payments::quote_message(merchant, b"s3", sui, 30_000, 12, MONTH_MS, b"acct1", 61_000, b"n3") == vectors::too_far_message());
    assert!(chain_payments::quote_message(merchant, b"s4", sui, 5000, 1, 0, b"", 61_000, b"n4") == vectors::one_off_message());
    clock.destroy_for_testing();
    s.end();
}

#[test]
/// Paying with a larger coin takes exactly the quoted amount (the 0.2 % platform fee to the treasury, the rest to the recipient) and returns the change to the payer.
fun pays_exactly_and_returns_the_change() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 7000);
    s.next_tx(PAYER);
    {
        // 0.2 % of 5000 to the platform treasury (the publisher, OWNER, in tests), the rest to the merchant.
        let to_recipient = s.take_from_address<Coin<SUI>>(RECIPIENT);
        assert!(to_recipient.value() == 4990);
        ts::return_to_address(RECIPIENT, to_recipient);
        let to_treasury = s.take_from_address<Coin<SUI>>(OWNER);
        assert!(to_treasury.value() == 10);
        ts::return_to_address(OWNER, to_treasury);
        let change = s.take_from_sender<Coin<SUI>>();
        assert!(change.value() == 2000);
        s.return_to_sender(change);
        let m = s.take_shared<Merchant>();
        assert!(chain_payments::paid_until(&m, b"acct1") == 1000 + 2 * MONTH_MS);
        assert!(chain_payments::nonce_used(&m, b"n1"));
        ts::return_shared(m);
    };
    clock.destroy_for_testing();
    s.end();
}

#[test]
/// Paying with exactly the quoted amount leaves the payer no change coin.
fun exact_payment_leaves_no_change_coin() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    s.next_tx(PAYER);
    assert!(!ts::has_most_recent_for_sender<Coin<SUI>>(&s));
    clock.destroy_for_testing();
    s.end();
}

#[test]
/// A second account may pay for the same subscription reference, and the paid-until time adds up (a gift extends the same ledger entry).
fun anyone_may_pay_for_a_reference_and_periods_add_up() {
    let (mut s, mut clock) = setup();
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    // A friend extends the same reference by one more month, a little later.
    clock.set_for_testing(2000);
    s.next_tx(FRIEND);
    {
        let c = coin(&mut s, 2500);
        let mut m = s.take_shared<Merchant>();
        let cfg = s.take_shared<PlatformConfig>();
        chain_payments::pay<SUI>(&cfg, &mut m, b"s2", 2500, 1, MONTH_MS, b"acct1", 61_000, b"n2", vectors::second_signature(), c, &clock, s.ctx());
        assert!(chain_payments::paid_until(&m, b"acct1") == 1000 + 3 * MONTH_MS);
        ts::return_shared(m);
        ts::return_shared(cfg);
    };
    clock.destroy_for_testing();
    s.end();
}

#[test]
/// A payment with no subscription reference and no period writes no ledger entry.
fun a_one_off_payment_extends_no_ledger() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    {
        let c = coin(&mut s, 5000);
        let mut m = s.take_shared<Merchant>();
        let cfg = s.take_shared<PlatformConfig>();
        chain_payments::pay<SUI>(&cfg, &mut m, b"s4", 5000, 1, 0, b"", 61_000, b"n4", vectors::one_off_signature(), c, &clock, s.ctx());
        assert!(chain_payments::paid_until(&m, b"") == 0);
        ts::return_shared(m);
        ts::return_shared(cfg);
    };
    clock.destroy_for_testing();
    s.end();
}

#[test, expected_failure(abort_code = chain_payments::ENonceUsed)]
/// The same quote cannot be paid twice. Aborts `ENonceUsed`.
fun a_quote_cannot_be_used_twice() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EQuoteExpired)]
/// A quote at or past its expiry is refused. Aborts `EQuoteExpired`.
fun an_expired_quote_is_refused() {
    let (mut s, mut clock) = setup();
    clock.set_for_testing(61_000);
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EQuoteTooLong)]
/// A quote valid for longer than the ceiling is refused, even though it is signed. Aborts `EQuoteTooLong`.
fun a_quote_valid_for_too_long_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    {
        let c = coin(&mut s, 5000);
        let mut m = s.take_shared<Merchant>();
        let cfg = s.take_shared<PlatformConfig>();
        chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, b"acct1", 1000 + 60 * 60 * 1000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
        ts::return_shared(m);
        ts::return_shared(cfg);
    };
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadSignature)]
/// Changing the amount of a signed quote makes the signature fail. Aborts `EBadSignature`.
fun a_changed_amount_breaks_the_signature() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    {
        let c = coin(&mut s, 5000);
        let mut m = s.take_shared<Merchant>();
        let cfg = s.take_shared<PlatformConfig>();
        chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 4000, 2, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
        ts::return_shared(m);
        ts::return_shared(cfg);
    };
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadSignature)]
/// Changing the subscription reference of a signed quote makes the signature fail. Aborts `EBadSignature`.
fun a_changed_reference_breaks_the_signature() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    {
        let c = coin(&mut s, 5000);
        let mut m = s.take_shared<Merchant>();
        let cfg = s.take_shared<PlatformConfig>();
        chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, b"someone-else", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
        ts::return_shared(m);
        ts::return_shared(cfg);
    };
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::ECoinNotAccepted)]
/// A coin type the merchant does not accept is refused. Aborts `ECoinNotAccepted`.
fun a_coin_type_not_accepted_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    {
        let c = coin::mint_for_testing<OTHER>(5000, s.ctx());
        let mut m = s.take_shared<Merchant>();
        let cfg = s.take_shared<PlatformConfig>();
        chain_payments::pay<OTHER>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
        ts::return_shared(m);
        ts::return_shared(cfg);
    };
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBelowMinimum)]
/// A validly signed quote below the merchant's on-chain minimum per unit is refused: a leaked quote key cannot sell below it. Aborts `EBelowMinimum`.
fun a_quote_below_the_minimum_is_refused_even_if_signed() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    {
        let cap = s.take_from_sender<MerchantCap>();
        let mut m = s.take_shared<Merchant>();
        chain_payments::set_accepted<SUI>(&cap, &mut m, 3000);
        ts::return_shared(m);
        s.return_to_sender(cap);
    };
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EInsufficientPayment)]
/// A coin worth less than the quoted amount is refused. Aborts `EInsufficientPayment`.
fun too_small_a_coin_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 4999);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::ETooFarAhead)]
/// A payment that would put the ledger further ahead of now than the merchant allows is refused. Aborts `ETooFarAhead`.
fun the_ledger_cannot_run_too_far_ahead() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    {
        let cap = s.take_from_sender<MerchantCap>();
        let mut m = s.take_shared<Merchant>();
        chain_payments::set_limits(&cap, &mut m, 12, 6 * MONTH_MS);
        ts::return_shared(m);
        s.return_to_sender(cap);
    };
    s.next_tx(PAYER);
    {
        let c = coin(&mut s, 30_000);
        let mut m = s.take_shared<Merchant>();
        let cfg = s.take_shared<PlatformConfig>();
        chain_payments::pay<SUI>(&cfg, &mut m, b"s3", 30_000, 12, MONTH_MS, b"acct1", 61_000, b"n3", vectors::too_far_signature(), c, &clock, s.ctx());
        ts::return_shared(m);
        ts::return_shared(cfg);
    };
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EPaused)]
/// A paused merchant refuses every payment. Aborts `EPaused`.
fun a_paused_merchant_takes_nothing() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    {
        let cap = s.take_from_sender<MerchantCap>();
        let mut m = s.take_shared<Merchant>();
        chain_payments::set_paused(&cap, &mut m, true);
        ts::return_shared(m);
        s.return_to_sender(cap);
    };
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadLimits)]
/// `create_merchant` refuses a `max_units` above the hard ceiling (121 against 120). Aborts `EBadLimits`.
fun limits_have_a_hard_ceiling() {
    let mut s = ts::begin(OWNER);
    let cap = chain_payments::create_merchant(RECIPIENT, vectors::public_key(), 121, MONTH_MS, s.ctx());
    chain_payments::destroy_cap_for_testing(cap);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadKey)]
/// `create_merchant` refuses a quote key that is not 32 bytes. Aborts `EBadKey`.
fun a_key_must_be_32_bytes() {
    let mut s = ts::begin(OWNER);
    let cap = chain_payments::create_merchant(RECIPIENT, x"00", 12, MONTH_MS, s.ctx());
    chain_payments::destroy_cap_for_testing(cap);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadRecipient)]
/// `create_merchant` refuses the zero address as the recipient. Aborts `EBadRecipient`.
fun a_merchant_cannot_pay_the_zero_address() {
    let mut s = ts::begin(OWNER);
    let cap = chain_payments::create_merchant(@0x0, vectors::public_key(), 12, MONTH_MS, s.ctx());
    chain_payments::destroy_cap_for_testing(cap);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadRecipient)]
/// `propose_recipient` refuses the zero address. Aborts `EBadRecipient`.
fun the_zero_address_cannot_be_proposed() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    chain_payments::propose_recipient(&cap, &mut m, @0x0, &clock);
    abort 99
}

#[test]
/// A proposed recipient changes nothing until confirmed: the recipient stays the same, and `confirm_recipient` at exactly the delay makes the proposal the recipient.
fun a_new_recipient_waits_for_the_delay() {
    let (mut s, mut clock) = setup();
    s.next_tx(OWNER);
    {
        let cap = s.take_from_sender<MerchantCap>();
        let mut m = s.take_shared<Merchant>();
        chain_payments::propose_recipient(&cap, &mut m, FRIEND, &clock);
        assert!(chain_payments::recipient(&m) == RECIPIENT);
        clock.set_for_testing(1000 + 2 * 24 * 60 * 60 * 1000);
        chain_payments::confirm_recipient(&cap, &mut m, &clock);
        assert!(chain_payments::recipient(&m) == FRIEND);
        ts::return_shared(m);
        s.return_to_sender(cap);
    };
    clock.destroy_for_testing();
    s.end();
}

#[test, expected_failure(abort_code = chain_payments::ERecipientNotYetDue)]
/// Confirming a proposed recipient before the delay has passed is refused. Aborts `ERecipientNotYetDue`.
fun a_new_recipient_cannot_be_confirmed_early() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    {
        let cap = s.take_from_sender<MerchantCap>();
        let mut m = s.take_shared<Merchant>();
        chain_payments::propose_recipient(&cap, &mut m, FRIEND, &clock);
        chain_payments::confirm_recipient(&cap, &mut m, &clock);
        ts::return_shared(m);
        s.return_to_sender(cap);
    };
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EWrongCap)]
/// A `MerchantCap` of another merchant cannot govern this one. Aborts `EWrongCap`.
fun another_merchants_cap_has_no_power() {
    let (mut s, clock) = setup();
    s.next_tx(FRIEND);
    let other = chain_payments::create_merchant(FRIEND, vectors::public_key(), 12, MONTH_MS, s.ctx());
    s.next_tx(FRIEND);
    {
        let mut m = s.take_shared_by_id<Merchant>(object::id_from_address(@0x034401905bebdf8c04f3cd5f04f442a39372c8dc321c29edfb4f9cb30b23ab96));
        chain_payments::set_paused(&other, &mut m, true);
        ts::return_shared(m);
    };
    chain_payments::destroy_cap_for_testing(other);
    clock.destroy_for_testing();
    abort 99
}

#[test]
/// Once a quote has expired, anyone may prune its nonce (the merchant forgets it); a nonce in the list that was never used is ignored.
fun expired_nonces_can_be_pruned_by_anyone() {
    let (mut s, mut clock) = setup();
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    clock.set_for_testing(61_000);
    s.next_tx(FRIEND);
    {
        let mut m = s.take_shared<Merchant>();
        chain_payments::prune_nonces(&mut m, vector[b"n1", b"never-used"], &clock);
        assert!(!chain_payments::nonce_used(&m, b"n1"));
        ts::return_shared(m);
    };
    clock.destroy_for_testing();
    s.end();
}

#[test, expected_failure(abort_code = chain_payments::ENotExpired)]
/// A nonce whose quote has not expired cannot be pruned. Aborts `ENotExpired`.
fun live_nonces_cannot_be_pruned() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    s.next_tx(FRIEND);
    {
        let mut m = s.take_shared<Merchant>();
        chain_payments::prune_nonces(&mut m, vector[b"n1"], &clock);
        ts::return_shared(m);
    };
    abort 99
}

#[test]
/// The read functions report what governance set: recipient, key, pause, minimums, the version, the pending recipient, and the effect of every setter.
fun reads_and_governance_round_trip() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    {
        let cap = s.take_from_sender<MerchantCap>();
        let mut m = s.take_shared<Merchant>();
        assert!(chain_payments::recipient(&m) == RECIPIENT);
        assert!(chain_payments::quote_key(&m) == vectors::public_key());
        assert!(!chain_payments::is_paused(&m));
        assert!(chain_payments::minimum_per_unit<SUI>(&m) == option::some(1000));
        assert!(chain_payments::minimum_per_unit<OTHER>(&m).is_none());
        assert!(chain_payments::package_version() == 1);
        assert!(chain_payments::pending_recipient(&m).is_none());
        chain_payments::propose_recipient(&cap, &mut m, FRIEND, &clock);
        assert!(chain_payments::pending_recipient(&m).is_some());
        chain_payments::cancel_recipient(&cap, &mut m);
        assert!(chain_payments::pending_recipient(&m).is_none());
        chain_payments::remove_accepted<SUI>(&cap, &mut m);
        chain_payments::remove_accepted<OTHER>(&cap, &mut m);
        assert!(chain_payments::minimum_per_unit<SUI>(&m).is_none());
        let new_key = x"1111111111111111111111111111111111111111111111111111111111111111";
        chain_payments::set_quote_key(&cap, &mut m, new_key);
        assert!(chain_payments::quote_key(&m) == new_key);
        chain_payments::set_paused(&cap, &mut m, true);
        assert!(chain_payments::is_paused(&m));
        ts::return_shared(m);
        s.return_to_sender(cap);
    };
    clock.destroy_for_testing();
    s.end();
}

#[test, expected_failure(abort_code = chain_payments::EBadKey)]
/// `set_quote_key` refuses a key that is not 32 bytes. Aborts `EBadKey`.
fun a_rotated_key_must_be_32_bytes() {
    let (mut s, _clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    chain_payments::set_quote_key(&cap, &mut m, x"0102");
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::ENoPendingRecipient)]
/// `confirm_recipient` with nothing proposed is refused. Aborts `ENoPendingRecipient`.
fun confirming_without_a_proposal_fails() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    chain_payments::confirm_recipient(&cap, &mut m, &clock);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EZeroUnits)]
/// A payment of zero units is refused. Aborts `EZeroUnits`.
fun zero_units_are_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 5000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 0, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::ETooManyUnits)]
/// A payment of more units than the merchant's limit is refused. Aborts `ETooManyUnits`.
fun more_units_than_the_limit_are_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 50_000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 50_000, 13, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadIdentifier)]
/// An empty session identifier is refused. Aborts `EBadIdentifier`.
fun an_empty_session_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 5000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, b"", 5000, 2, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EWrongVersion)]
/// A merchant at another package version refuses payments. Aborts `EWrongVersion`.
fun an_old_merchant_version_refuses_payments() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 5000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::set_version_for_testing(&mut m, 0);
    chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EWrongVersion)]
/// A merchant at another package version refuses governance calls. Aborts `EWrongVersion`.
fun an_old_merchant_version_refuses_governance() {
    let (mut s, _clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    chain_payments::set_version_for_testing(&mut m, 0);
    chain_payments::set_paused(&cap, &mut m, true);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadLimits)]
/// `set_limits` refuses a `max_ahead_ms` above its hard ceiling (121 months against 120). Aborts `EBadLimits`.
fun set_limits_checks_the_ceiling() {
    let (mut s, _clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    chain_payments::set_limits(&cap, &mut m, 12, 121 * MONTH_MS);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadIdentifier)]
/// A session identifier longer than the bound is refused. Aborts `EBadIdentifier`.
fun a_too_long_session_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 5000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, x"6161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161", 5000, 2, MONTH_MS, b"acct1", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadIdentifier)]
/// An empty nonce is refused. Aborts `EBadIdentifier`.
fun an_empty_nonce_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 5000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, b"acct1", 61_000, b"", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadIdentifier)]
/// A nonce longer than the bound is refused. Aborts `EBadIdentifier`.
fun a_too_long_nonce_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 5000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, b"acct1", 61_000, x"6161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadIdentifier)]
/// A subscription reference longer than the bound is refused. Aborts `EBadIdentifier`.
fun a_too_long_reference_is_refused() {
    let (mut s, clock) = setup();
    s.next_tx(PAYER);
    let c = coin(&mut s, 5000);
    let mut m = s.take_shared<Merchant>();
    let cfg = s.take_shared<PlatformConfig>();
    chain_payments::pay<SUI>(&cfg, &mut m, b"s1", 5000, 2, MONTH_MS, x"6161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161616161", 61_000, b"n1", vectors::basic_signature(), c, &clock, s.ctx());
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadLimits)]
/// A `max_units` of 0 is refused. Aborts `EBadLimits`.
fun zero_max_units_is_refused() {
    let mut s = ts::begin(OWNER);
    let cap = chain_payments::create_merchant(RECIPIENT, vectors::public_key(), 0, MONTH_MS, s.ctx());
    chain_payments::destroy_cap_for_testing(cap);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadLimits)]
/// A `max_ahead_ms` of 0 is refused. Aborts `EBadLimits`.
fun zero_max_ahead_is_refused() {
    let mut s = ts::begin(OWNER);
    let cap = chain_payments::create_merchant(RECIPIENT, vectors::public_key(), 12, 0, s.ctx());
    chain_payments::destroy_cap_for_testing(cap);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EZeroMinimum)]
/// `set_accepted` with a minimum of 0 is refused: a zero minimum would let a quote key sign a payment of nothing. Aborts `EZeroMinimum`.
fun a_zero_minimum_is_refused() {
    let (mut s, _clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    chain_payments::set_accepted<OTHER>(&cap, &mut m, 0);
    abort 99
}

#[test]
/// Every governance change emits its own event carrying the old and the new values (accepted coins, the quote key, the recipient proposal and its confirmation).
fun governance_changes_emit_their_old_and_new_values() {
    let (mut s, mut clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    let id = object::id(&m);

    chain_payments::set_accepted<SUI>(&cap, &mut m, 2000);
    chain_payments::remove_accepted<SUI>(&cap, &mut m);
    let accepted = sui::event::events_by_type<chain_payments::AcceptedChanged>();
    assert!(accepted == vector[
        chain_payments::accepted_changed_for_testing<SUI>(id, option::some(2000)),
        chain_payments::accepted_changed_for_testing<SUI>(id, option::none()),
    ]);

    let new_key = x"0101010101010101010101010101010101010101010101010101010101010101";
    chain_payments::set_quote_key(&cap, &mut m, new_key);
    assert!(sui::event::events_by_type<chain_payments::QuoteKeyChanged>() == vector[
        chain_payments::quote_key_changed_for_testing(id, vectors::public_key(), new_key),
    ]);

    chain_payments::propose_recipient(&cap, &mut m, FRIEND, &clock);
    let due = clock.timestamp_ms() + chain_payments::recipient_delay_ms();
    assert!(sui::event::events_by_type<chain_payments::RecipientProposed>() == vector[
        chain_payments::recipient_proposed_for_testing(id, RECIPIENT, FRIEND, due),
    ]);
    clock.set_for_testing(due);
    chain_payments::confirm_recipient(&cap, &mut m, &clock);
    assert!(sui::event::events_by_type<chain_payments::RecipientChanged>() == vector[
        chain_payments::recipient_changed_for_testing(id, RECIPIENT, FRIEND),
    ]);

    ts::return_shared(m);
    s.return_to_sender(cap);
    clock.destroy_for_testing();
    s.end();
}

#[test]
/// The platform fee rounds down (5000 at 20 bps is 10; 499 is 0; `u64::MAX` does not overflow), can be set up to its ceiling and to 0, and each change of the fee or the treasury emits `PlatformConfigChanged`.
fun the_platform_fee_rounds_down_has_a_ceiling_and_its_changes_are_events() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    let admin = s.take_from_sender<PlatformAdminCap>();
    let mut cfg = s.take_shared<PlatformConfig>();
    assert!(chain_payments::platform_fee_bps(&cfg) == 20);
    assert!(chain_payments::platform_treasury(&cfg) == OWNER);
    assert!(chain_payments::platform_fee(&cfg, 5000) == 10);
    // Below one unit of fee, nothing is taken.
    assert!(chain_payments::platform_fee(&cfg, 499) == 0);
    assert!(chain_payments::platform_fee(&cfg, 18_446_744_073_709_551_615) == 36_893_488_147_419_103);
    chain_payments::set_platform_fee_bps(&admin, &mut cfg, chain_payments::max_fee_bps());
    assert!(chain_payments::platform_fee(&cfg, 5000) == 50);
    chain_payments::set_platform_fee_bps(&admin, &mut cfg, 0);
    assert!(chain_payments::platform_fee(&cfg, 5000) == 0);
    chain_payments::set_platform_treasury(&admin, &mut cfg, FRIEND);
    assert!(chain_payments::platform_treasury(&cfg) == FRIEND);
    assert!(sui::event::events_by_type<chain_payments::PlatformConfigChanged>().length() == 3);
    ts::return_shared(cfg);
    s.return_to_sender(admin);
    clock.destroy_for_testing();
    s.end();
}

#[test, expected_failure(abort_code = chain_payments::EFeeTooHigh)]
/// `set_platform_fee_bps` above the ceiling is refused. Aborts `EFeeTooHigh`.
fun the_platform_fee_cannot_exceed_its_ceiling() {
    let (mut s, _clock) = setup();
    s.next_tx(OWNER);
    let admin = s.take_from_sender<PlatformAdminCap>();
    let mut cfg = s.take_shared<PlatformConfig>();
    chain_payments::set_platform_fee_bps(&admin, &mut cfg, chain_payments::max_fee_bps() + 1);
    abort 99
}

#[test, expected_failure(abort_code = chain_payments::EBadRecipient)]
/// `set_platform_treasury` refuses the zero address. Aborts `EBadRecipient`.
fun the_platform_treasury_is_never_the_zero_address() {
    let (mut s, _clock) = setup();
    s.next_tx(OWNER);
    let admin = s.take_from_sender<PlatformAdminCap>();
    let mut cfg = s.take_shared<PlatformConfig>();
    chain_payments::set_platform_treasury(&admin, &mut cfg, @0x0);
    abort 99
}

#[test]
/// With a fee of 0 the whole amount goes to the recipient and the treasury receives no zero-value coin.
fun a_zero_fee_sends_the_whole_amount_to_the_merchant() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    {
        let admin = s.take_from_sender<PlatformAdminCap>();
        let mut cfg = s.take_shared<PlatformConfig>();
        chain_payments::set_platform_fee_bps(&admin, &mut cfg, 0);
        ts::return_shared(cfg);
        s.return_to_sender(admin);
    };
    s.next_tx(PAYER);
    pay_basic(&mut s, &clock, 5000);
    s.next_tx(PAYER);
    {
        let to_recipient = s.take_from_address<Coin<SUI>>(RECIPIENT);
        assert!(to_recipient.value() == 5000);
        ts::return_to_address(RECIPIENT, to_recipient);
        // No zero-value coin for the treasury.
        assert!(!ts::has_most_recent_for_address<Coin<SUI>>(OWNER));
    };
    clock.destroy_for_testing();
    s.end();
}

#[test]
/// Every negative vector (a valid signature with one quote field changed, or truncated) fails verification, while the basic vector itself still verifies.
fun every_negative_vector_fails_verification() {
    // A valid signature with any one quote field changed, or truncated, never verifies (tests/vectors.json "negative").
    let msgs = vectors::negative_messages();
    let sigs = vectors::negative_signatures();
    assert!(msgs.length() == 10 && sigs.length() == 10);
    let mut i = 0;
    while (i < msgs.length()) {
        assert!(!sui::ed25519::ed25519_verify(&sigs[i], &vectors::public_key(), &msgs[i]));
        i = i + 1;
    };
    // And the basic vector itself still does (the negatives fail because of their change, not the key).
    assert!(sui::ed25519::ed25519_verify(&vectors::basic_signature(), &vectors::public_key(), &vectors::basic_message()));
}

#[test]
/// `cancel_recipient` with nothing proposed changes nothing and emits no event.
fun cancelling_with_nothing_pending_changes_nothing() {
    let (mut s, clock) = setup();
    s.next_tx(OWNER);
    let cap = s.take_from_sender<MerchantCap>();
    let mut m = s.take_shared<Merchant>();
    chain_payments::cancel_recipient(&cap, &mut m);
    assert!(chain_payments::pending_recipient(&m).is_none());
    assert!(chain_payments::recipient(&m) == RECIPIENT);
    assert!(sui::event::events_by_type<chain_payments::RecipientProposalCancelled>().length() == 0);
    ts::return_shared(m);
    s.return_to_sender(cap);
    clock.destroy_for_testing();
    s.end();
}
