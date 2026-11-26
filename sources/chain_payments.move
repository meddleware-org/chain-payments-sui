// SPDX-License-Identifier: 0BSD
// Licensed under the 0BSD license; see the LICENSE file.

/// Chain Payments on Sui: exact, quoted payments to a merchant, with an optional prepaid-period ledger.
///
/// ## Model
///
/// A **`Merchant`** (a shared object, created by anyone) names who receives payments, the ed25519 public key that signs
/// its **quotes**, the coin types it accepts (each with a minimum amount per unit) and its limits. A merchant's
/// off-chain service (the Chain Payments service) issues a quote for a checkout session: an exact amount of one coin
/// type, valid for a short time, for a number of units (for example months of a plan), optionally extending a
/// subscription reference by `units × period_ms`.
///
/// `pay<T>` verifies the quote's signature, takes **exactly** the quoted amount from the payer's coin (the platform fee out
/// of it, the rest for the recipient), returns the change to the payer **in the same transaction**, extends the ledger and emits `Paid`. The
/// payer sees one exact price; there is no escrow and no refund step. Anyone may pay for any subscription reference
/// (a gift), and the reference is opaque (the merchant's own random identifier, never personal data).
///
/// ## What a leaked quote key can do
///
/// Sign quotes. Every quote must still be at or above the merchant's on-chain minimum per unit for its coin type, so a
/// leaked key can at worst sell at those minimums until the key is rotated (`set_quote_key`) or the merchant paused.
///
/// ## Governance
///
/// The `MerchantCap` sets the key, the accepted coins and minimums, the limits and the pause; a new recipient takes
/// effect only after `RECIPIENT_DELAY_MS` (proposed, then confirmed), so a stolen cap cannot redirect payments silently.
module chain_payments::chain_payments;

use std::ascii::String as AsciiString;
use std::type_name::{Self, TypeName};
use sui::bcs;
use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::ed25519;
use sui::event;
use sui::table::{Self, Table};
use sui::vec_map::{Self, VecMap};

// ── Constants ────────────────────────────────────────────────────────────────

/// The package version this code implements (bumped with a `migrate` at a behaviour-changing upgrade).
const VERSION: u64 = 1;
/// Domain separation for quote signatures.
const QUOTE_DOMAIN: vector<u8> = b"chain-payments:quote:v1";
/// A quote may be valid for at most this long from the time it is used (the service issues 120 s quotes).
const MAX_QUOTE_TTL_MS: u64 = 10 * 60 * 1000;
/// A proposed recipient takes effect after two days.
const RECIPIENT_DELAY_MS: u64 = 2 * 24 * 60 * 60 * 1000;
/// The longest any ledger may run ahead of now: 120 average months (365.25 / 12 days each).
const HARD_MAX_AHEAD_MS: u64 = 120 * 2_629_800_000;
/// The most units one payment may buy.
const HARD_MAX_UNITS: u64 = 120;
/// Bounds on opaque identifiers.
const MAX_ID_BYTES: u64 = 64;
/// The platform fee on every payment, in basis points of the quoted amount: 0.2 %, out of the merchant's share (the
/// payer always pays exactly the quote). The holder of `PlatformAdminCap` may change it, never above `MAX_FEE_BPS`.
const DEFAULT_FEE_BPS: u64 = 20;
/// The hard ceiling of the platform fee (1 %): a promise to every merchant of this package, which nobody can upgrade.
const MAX_FEE_BPS: u64 = 100;

// ── Errors ───────────────────────────────────────────────────────────────────

/// The merchant names another package version than this code (`Merchant.version != VERSION`).
const EWrongVersion: u64 = 0;
/// The merchant is paused: `pay` is refused until the cap holder unpauses it.
const EPaused: u64 = 1;
/// The quote's expiry is not after the current time.
const EQuoteExpired: u64 = 2;
/// The quote is valid for longer than `MAX_QUOTE_TTL_MS` from now.
const EQuoteTooLong: u64 = 3;
/// The quote's nonce was already used for this merchant (a quote can be paid once).
const ENonceUsed: u64 = 4;
/// The merchant does not accept this coin type.
const ECoinNotAccepted: u64 = 5;
/// The amount is below the merchant's minimum per unit times the units.
const EBelowMinimum: u64 = 6;
/// More units than the merchant's `max_units`.
const ETooManyUnits: u64 = 7;
/// The quote's ed25519 signature does not verify against the merchant's quote key.
const EBadSignature: u64 = 8;
/// The coin is worth less than the quoted amount.
const EInsufficientPayment: u64 = 9;
/// The subscription would be paid further ahead of now than the merchant's `max_ahead_ms`.
const ETooFarAhead: u64 = 10;
/// The `MerchantCap` belongs to another merchant.
const EWrongCap: u64 = 11;
/// A quote key must be exactly 32 bytes (an ed25519 public key).
const EBadKey: u64 = 12;
/// The session or nonce is empty or longer than `MAX_ID_BYTES`, or the subscription reference is longer than `MAX_ID_BYTES`.
const EBadIdentifier: u64 = 13;
/// `confirm_recipient` with no proposed recipient.
const ENoPendingRecipient: u64 = 14;
/// `confirm_recipient` before the proposal's delay has passed.
const ERecipientNotYetDue: u64 = 15;
/// `max_units` or `max_ahead_ms` is zero or above its hard ceiling (`HARD_MAX_UNITS`, `HARD_MAX_AHEAD_MS`).
const EBadLimits: u64 = 16;
/// `prune_nonces` named a nonce whose quote has not expired yet.
const ENotExpired: u64 = 17;
/// A payment of zero units.
const EZeroUnits: u64 = 18;
/// The zero address given as a merchant recipient or as the platform treasury (money sent there would be lost).
const EBadRecipient: u64 = 19;
/// `set_accepted` with a minimum of 0.
const EZeroMinimum: u64 = 20;
/// A platform fee above `MAX_FEE_BPS`.
const EFeeTooHigh: u64 = 21;

// ── Objects ──────────────────────────────────────────────────────────────────

/// A proposed new recipient and the time from which `confirm_recipient` may apply it.
public struct PendingRecipient has copy, drop, store {
    recipient: address,
    effective_ms: u64,
}

/// A merchant: who is paid, who signs quotes, what is accepted, the limits, the used nonces and the prepaid-period ledger. Shared; changed only through its `MerchantCap`, and by `pay` and `prune_nonces`.
public struct Merchant has key {
    id: UID,
    version: u64,
    recipient: address,
    pending_recipient: Option<PendingRecipient>,
    /// ed25519 public key (32 bytes) that signs this merchant's quotes.
    quote_key: vector<u8>,
    paused: bool,
    /// Accepted coin types → minimum amount per unit (in the coin's smallest unit).
    accepted: VecMap<TypeName, u64>,
    max_units: u64,
    max_ahead_ms: u64,
    /// Used quote nonces → the quote's expiry (pruned by anyone once expired).
    nonces: Table<vector<u8>, u64>,
    /// Subscription references → paid until (ms since the epoch).
    ledger: Table<vector<u8>, u64>,
}

/// Created once when the package is published, then shared: where the platform fee goes and how much it is.
public struct PlatformConfig has key {
    id: UID,
    treasury: address,
    fee_bps: u64,
}

/// Authorises changes to `PlatformConfig` (minted to the publisher; on mainnet, held by the entity's multisig).
public struct PlatformAdminCap has key, store {
    id: UID,
}

/// Authority over exactly one `Merchant` (bound by `merchant_id`).
public struct MerchantCap has key, store {
    id: UID,
    merchant_id: ID,
}

// ── Events ───────────────────────────────────────────────────────────────────

/// Emitted when a merchant is created.
public struct MerchantCreated has copy, drop {
    merchant_id: ID,
    recipient: address,
}

/// Emitted by every payment: what was paid, by whom, for which session and subscription reference, and how the amount was split.
public struct Paid has copy, drop {
    merchant_id: ID,
    session: vector<u8>,
    payer: address,
    coin_type: AsciiString,
    amount: u64,
    units: u64,
    subscription_ref: vector<u8>,
    /// 0 when the payment extends no ledger.
    paid_until_ms: u64,
    nonce: vector<u8>,
    /// Of `amount`, what went to the platform treasury; the merchant's recipient received the rest.
    platform_fee: u64,
}

// Every governance change has its own event carrying the old and new values, so a watcher can alert on (and stop
// quoting for) an unexpected change from the event alone. The recipient change is the one with a delay: its proposal
// is public for RECIPIENT_DELAY_MS before it can take effect, which is only useful while someone watches.

/// Emitted when a new recipient is proposed; it can take effect from `effective_ms`.
public struct RecipientProposed has copy, drop {
    merchant_id: ID,
    current: address,
    proposed: address,
    effective_ms: u64,
}

/// Emitted when a proposed recipient is withdrawn before it took effect.
public struct RecipientProposalCancelled has copy, drop {
    merchant_id: ID,
    proposed: address,
}

/// Emitted when a proposed recipient takes effect.
public struct RecipientChanged has copy, drop {
    merchant_id: ID,
    old: address,
    new: address,
}

/// Emitted when the quote key is rotated, with the old and new keys.
public struct QuoteKeyChanged has copy, drop {
    merchant_id: ID,
    old_key: vector<u8>,
    new_key: vector<u8>,
}

/// `min_per_unit` is none when the coin type is no longer accepted.
public struct AcceptedChanged has copy, drop {
    merchant_id: ID,
    coin_type: AsciiString,
    min_per_unit: Option<u64>,
}

/// Emitted when the merchant is paused or unpaused.
public struct PausedChanged has copy, drop {
    merchant_id: ID,
    paused: bool,
}

/// Emitted when the platform treasury or fee changes, with the old and new values.
public struct PlatformConfigChanged has copy, drop {
    config_id: ID,
    old_treasury: address,
    treasury: address,
    old_fee_bps: u64,
    fee_bps: u64,
}

/// Emitted when a merchant's limits change.
public struct LimitsChanged has copy, drop {
    merchant_id: ID,
    max_units: u64,
    max_ahead_ms: u64,
}

// ── Creation ─────────────────────────────────────────────────────────────────

/// Called once on publish: shares the `PlatformConfig` (treasury = the publisher, the default fee) and gives the publisher the `PlatformAdminCap`.
fun init(ctx: &mut TxContext) {
    // The publisher is the first treasury and holds the admin cap; both can be changed later (on mainnet the cap is held by the entity's multisig).
    transfer::share_object(PlatformConfig { id: object::new(ctx), treasury: ctx.sender(), fee_bps: DEFAULT_FEE_BPS });
    transfer::public_transfer(PlatformAdminCap { id: object::new(ctx) }, ctx.sender());
}

/// The platform fee for `amount` (rounded down).
public fun platform_fee(config: &PlatformConfig, amount: u64): u64 {
    (((amount as u128) * (config.fee_bps as u128) / 10_000) as u64)
}

/// The address the platform fee is sent to.
public fun platform_treasury(config: &PlatformConfig): address { config.treasury }

/// The platform fee in basis points of the quoted amount.
public fun platform_fee_bps(config: &PlatformConfig): u64 { config.fee_bps }

/// The hard ceiling of the platform fee (`MAX_FEE_BPS`).
public fun max_fee_bps(): u64 { MAX_FEE_BPS }

/// Sets the platform fee. Aborts `EFeeTooHigh` above `MAX_FEE_BPS`; emits `PlatformConfigChanged`.
public fun set_platform_fee_bps(_: &PlatformAdminCap, config: &mut PlatformConfig, fee_bps: u64) {
    assert!(fee_bps <= MAX_FEE_BPS, EFeeTooHigh);
    let old_fee_bps = config.fee_bps;
    config.fee_bps = fee_bps;
    config_changed(config, config.treasury, old_fee_bps);
}

/// The treasury is never the zero address (fees sent there would be lost).
public fun set_platform_treasury(_: &PlatformAdminCap, config: &mut PlatformConfig, treasury: address) {
    assert!(treasury != @0x0, EBadRecipient);
    let old_treasury = config.treasury;
    config.treasury = treasury;
    config_changed(config, old_treasury, config.fee_bps);
}

/// Emits `PlatformConfigChanged` with the configuration as it now stands and the values before the change.
fun config_changed(config: &PlatformConfig, old_treasury: address, old_fee_bps: u64) {
    event::emit(PlatformConfigChanged {
        config_id: object::id(config),
        old_treasury,
        treasury: config.treasury,
        old_fee_bps,
        fee_bps: config.fee_bps,
    });
}

/// Creates (and shares) a merchant; returns its capability to the caller. Permissionless.
public fun create_merchant(
    recipient: address,
    quote_key: vector<u8>,
    max_units: u64,
    max_ahead_ms: u64,
    ctx: &mut TxContext,
): MerchantCap {
    // An ed25519 public key is 32 bytes; a zero recipient would burn every payment.
    assert!(quote_key.length() == 32, EBadKey);
    assert!(recipient != @0x0, EBadRecipient);
    check_limits(max_units, max_ahead_ms);
    let merchant = Merchant {
        id: object::new(ctx),
        version: VERSION,
        recipient,
        pending_recipient: option::none(),
        quote_key,
        paused: false,
        accepted: vec_map::empty(),
        max_units,
        max_ahead_ms,
        nonces: table::new(ctx),
        ledger: table::new(ctx),
    };
    let merchant_id = object::id(&merchant);
    event::emit(MerchantCreated { merchant_id, recipient });
    transfer::share_object(merchant);
    MerchantCap { id: object::new(ctx), merchant_id }
}

// ── Paying ───────────────────────────────────────────────────────────────────

/// The exact bytes a quote signature covers: the domain tag, then each field in BCS.
public fun quote_message(
    merchant_id: ID,
    session: vector<u8>,
    coin_type: AsciiString,
    amount: u64,
    units: u64,
    period_ms: u64,
    subscription_ref: vector<u8>,
    expires_ms: u64,
    nonce: vector<u8>,
): vector<u8> {
    // Start from the domain tag, so a signature for this message can never be valid for another kind of message.
    let mut msg = QUOTE_DOMAIN;
    msg.append(bcs::to_bytes(&merchant_id));
    msg.append(bcs::to_bytes(&session));
    msg.append(bcs::to_bytes(&coin_type));
    msg.append(bcs::to_bytes(&amount));
    msg.append(bcs::to_bytes(&units));
    msg.append(bcs::to_bytes(&period_ms));
    msg.append(bcs::to_bytes(&subscription_ref));
    msg.append(bcs::to_bytes(&expires_ms));
    msg.append(bcs::to_bytes(&nonce));
    msg
}

/// Pays a signed quote with a coin of type `T`: exactly `amount` is taken from `payment` (`platform_fee` of it to the platform
/// treasury, the rest to the merchant's recipient), and the rest of `payment` goes back to the sender in this transaction. With a non-empty `subscription_ref` and a `period_ms`, the ledger entry
/// is extended by `units × period_ms` from the later of now and its current end.
#[allow(lint(self_transfer))]
public fun pay<T>(
    config: &PlatformConfig,
    merchant: &mut Merchant,
    session: vector<u8>,
    amount: u64,
    units: u64,
    period_ms: u64,
    subscription_ref: vector<u8>,
    expires_ms: u64,
    nonce: vector<u8>,
    signature: vector<u8>,
    mut payment: Coin<T>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    // The merchant must be at this package version and not paused; a paused merchant refuses every payment.
    assert!(merchant.version == VERSION, EWrongVersion);
    assert!(!merchant.paused, EPaused);
    let now = clock.timestamp_ms();
    // The quote must be unexpired and not valid for longer than the ceiling, so a leaked signed quote stops working within `MAX_QUOTE_TTL_MS`.
    assert!(now < expires_ms, EQuoteExpired);
    assert!(expires_ms - now <= MAX_QUOTE_TTL_MS, EQuoteTooLong);
    // Units and identifiers are bounded (the identifiers are opaque and stored in tables and events).
    assert!(units > 0, EZeroUnits);
    assert!(units <= merchant.max_units, ETooManyUnits);
    assert!(
        session.length() > 0 && session.length() <= MAX_ID_BYTES && nonce.length() > 0 && nonce.length() <= MAX_ID_BYTES
            && subscription_ref.length() <= MAX_ID_BYTES,
        EBadIdentifier,
    );
    // A nonce pays once. It is recorded below, after the payment succeeded.
    assert!(!merchant.nonces.contains(nonce), ENonceUsed);

    // The merchant's minimum per unit is on chain, so even a leaked quote key cannot sell below it (u128 so the product cannot overflow).
    let coin_type = type_name::with_defining_ids<T>();
    assert!(merchant.accepted.contains(&coin_type), ECoinNotAccepted);
    let min_per_unit = *merchant.accepted.get(&coin_type);
    assert!((amount as u128) >= (min_per_unit as u128) * (units as u128), EBelowMinimum);

    // The signature covers every field the payment uses (see `quote_message`), including the merchant's id, so a quote cannot be replayed on another merchant.
    let merchant_id = object::id(merchant);
    let coin_name = coin_type.into_string();
    let msg = quote_message(
        merchant_id,
        session,
        coin_name,
        amount,
        units,
        period_ms,
        subscription_ref,
        expires_ms,
        nonce,
    );
    assert!(ed25519::ed25519_verify(&signature, &merchant.quote_key, &msg), EBadSignature);

    // Exact take (the platform fee out of it, the rest to the merchant), change back in the same transaction.
    assert!(payment.value() >= amount, EInsufficientPayment);
    let mut take = payment.split(amount, ctx);
    let fee = platform_fee(config, amount);
    if (fee > 0) {
        transfer::public_transfer(take.split(fee, ctx), config.treasury);
    };
    transfer::public_transfer(take, merchant.recipient);
    if (payment.value() > 0) {
        transfer::public_transfer(payment, ctx.sender());
    } else {
        coin::destroy_zero(payment);
    };

    // Remember the nonce until the quote expires; after that anyone may prune it (`prune_nonces`) and take the storage rebate.
    merchant.nonces.add(nonce, expires_ms);

    // The prepaid-period ledger: only for a payment with a subscription reference and a period. The new end is `units × period_ms` after the later of now and the current end.
    let mut paid_until_ms = 0;
    if (subscription_ref.length() > 0 && period_ms > 0) {
        let extension = (units as u128) * (period_ms as u128);
        let current = if (merchant.ledger.contains(subscription_ref)) {
            *merchant.ledger.borrow(subscription_ref)
        } else { 0 };
        let start = if (current > now) { current } else { now };
        let end = (start as u128) + extension;
        assert!(end - (now as u128) <= (merchant.max_ahead_ms as u128), ETooFarAhead);
        paid_until_ms = (end as u64);
        if (merchant.ledger.contains(subscription_ref)) {
            *merchant.ledger.borrow_mut(subscription_ref) = paid_until_ms;
        } else {
            merchant.ledger.add(subscription_ref, paid_until_ms);
        };
    };

    event::emit(Paid {
        merchant_id,
        session,
        payer: ctx.sender(),
        coin_type: coin_name,
        amount,
        units,
        subscription_ref,
        paid_until_ms,
        nonce,
        platform_fee: fee,
    });
}

/// Removes used nonces whose quotes have expired (their storage rebate goes to the caller). Permissionless.
public fun prune_nonces(merchant: &mut Merchant, nonces: vector<vector<u8>>, clock: &Clock) {
    let now = clock.timestamp_ms();
    let mut i = 0;
    while (i < nonces.length()) {
        let n = nonces[i];
        if (merchant.nonces.contains(n)) {
            let expires = *merchant.nonces.borrow(n);
            assert!(expires <= now, ENotExpired);
            merchant.nonces.remove(n);
        };
        i = i + 1;
    };
}

// ── Reads ────────────────────────────────────────────────────────────────────

/// The time (ms since the epoch) a subscription reference is paid until, or 0 if it has no ledger entry.
public fun paid_until(merchant: &Merchant, subscription_ref: vector<u8>): u64 {
    if (merchant.ledger.contains(subscription_ref)) { *merchant.ledger.borrow(subscription_ref) } else { 0 }
}

/// The address that receives each payment (less the platform fee).
public fun recipient(merchant: &Merchant): address { merchant.recipient }

/// The ed25519 public key that signs this merchant's quotes.
public fun quote_key(merchant: &Merchant): vector<u8> { merchant.quote_key }

/// Whether the merchant is paused.
public fun is_paused(merchant: &Merchant): bool { merchant.paused }

/// The minimum amount per unit for coin type `T`, or `none` if the merchant does not accept it.
public fun minimum_per_unit<T>(merchant: &Merchant): Option<u64> {
    let t = type_name::with_defining_ids<T>();
    if (merchant.accepted.contains(&t)) { option::some(*merchant.accepted.get(&t)) } else { option::none() }
}

/// Whether a quote nonce has been used (and not yet pruned).
public fun nonce_used(merchant: &Merchant, nonce: vector<u8>): bool { merchant.nonces.contains(nonce) }

/// This package's `VERSION`.
public fun package_version(): u64 { VERSION }

/// How long a proposed recipient waits before it can take effect (`RECIPIENT_DELAY_MS`).
public fun recipient_delay_ms(): u64 { RECIPIENT_DELAY_MS }

// ── Governance (MerchantCap) ─────────────────────────────────────────────────

/// Aborts unless the cap belongs to the merchant and the merchant is at this package version. Every governance function starts with it.
fun check_cap(cap: &MerchantCap, merchant: &Merchant) {
    assert!(cap.merchant_id == object::id(merchant), EWrongCap);
    assert!(merchant.version == VERSION, EWrongVersion);
}

/// Aborts `EBadLimits` unless both limits are above zero and at or below their hard ceilings.
fun check_limits(max_units: u64, max_ahead_ms: u64) {
    assert!(max_units > 0 && max_units <= HARD_MAX_UNITS, EBadLimits);
    assert!(max_ahead_ms > 0 && max_ahead_ms <= HARD_MAX_AHEAD_MS, EBadLimits);
}

/// Accepts coin type `T` (or changes its minimum per unit). The minimum is at least 1 of the coin's smallest unit: a
/// zero minimum would let a quote key sign a payment of nothing.
public fun set_accepted<T>(cap: &MerchantCap, merchant: &mut Merchant, min_per_unit: u64) {
    check_cap(cap, merchant);
    assert!(min_per_unit > 0, EZeroMinimum);
    let t = type_name::with_defining_ids<T>();
    if (merchant.accepted.contains(&t)) {
        *merchant.accepted.get_mut(&t) = min_per_unit;
    } else {
        merchant.accepted.insert(t, min_per_unit);
    };
    event::emit(AcceptedChanged {
        merchant_id: object::id(merchant),
        coin_type: t.into_string(),
        min_per_unit: option::some(min_per_unit),
    });
}

/// Stops accepting coin type `T` (a no-op if it was not accepted); emits `AcceptedChanged` with `min_per_unit` none.
public fun remove_accepted<T>(cap: &MerchantCap, merchant: &mut Merchant) {
    check_cap(cap, merchant);
    let t = type_name::with_defining_ids<T>();
    if (merchant.accepted.contains(&t)) {
        merchant.accepted.remove(&t);
    };
    event::emit(AcceptedChanged { merchant_id: object::id(merchant), coin_type: t.into_string(), min_per_unit: option::none() });
}

/// Rotates the quote key (32 bytes, else `EBadKey`); emits `QuoteKeyChanged`. Quotes signed by the old key stop verifying at once.
public fun set_quote_key(cap: &MerchantCap, merchant: &mut Merchant, quote_key: vector<u8>) {
    check_cap(cap, merchant);
    assert!(quote_key.length() == 32, EBadKey);
    let old_key = merchant.quote_key;
    merchant.quote_key = quote_key;
    event::emit(QuoteKeyChanged { merchant_id: object::id(merchant), old_key, new_key: quote_key });
}

/// Pauses or unpauses the merchant; emits `PausedChanged`. A paused merchant refuses every payment.
public fun set_paused(cap: &MerchantCap, merchant: &mut Merchant, paused: bool) {
    check_cap(cap, merchant);
    merchant.paused = paused;
    event::emit(PausedChanged { merchant_id: object::id(merchant), paused });
}

/// Sets `max_units` and `max_ahead_ms` within their hard ceilings (`EBadLimits`); emits `LimitsChanged`.
public fun set_limits(cap: &MerchantCap, merchant: &mut Merchant, max_units: u64, max_ahead_ms: u64) {
    check_cap(cap, merchant);
    check_limits(max_units, max_ahead_ms);
    merchant.max_units = max_units;
    merchant.max_ahead_ms = max_ahead_ms;
    event::emit(LimitsChanged { merchant_id: object::id(merchant), max_units, max_ahead_ms });
}

/// Proposes a new recipient; it takes effect after `RECIPIENT_DELAY_MS` with `confirm_recipient`. The zero address
/// (where coins are lost) is refused, as at creation.
public fun propose_recipient(cap: &MerchantCap, merchant: &mut Merchant, recipient: address, clock: &Clock) {
    check_cap(cap, merchant);
    assert!(recipient != @0x0, EBadRecipient);
    let effective_ms = clock.timestamp_ms() + RECIPIENT_DELAY_MS;
    merchant.pending_recipient = option::some(PendingRecipient { recipient, effective_ms });
    event::emit(RecipientProposed {
        merchant_id: object::id(merchant),
        current: merchant.recipient,
        proposed: recipient,
        effective_ms,
    });
}

/// Withdraws a proposed recipient (a no-op if there is none); emits `RecipientProposalCancelled`.
public fun cancel_recipient(cap: &MerchantCap, merchant: &mut Merchant) {
    check_cap(cap, merchant);
    if (merchant.pending_recipient.is_some()) {
        let p = merchant.pending_recipient.extract();
        event::emit(RecipientProposalCancelled { merchant_id: object::id(merchant), proposed: p.recipient });
    };
}

/// Applies the proposed recipient once its delay has passed (`ENoPendingRecipient`, `ERecipientNotYetDue`); emits `RecipientChanged`.
public fun confirm_recipient(cap: &MerchantCap, merchant: &mut Merchant, clock: &Clock) {
    check_cap(cap, merchant);
    assert!(merchant.pending_recipient.is_some(), ENoPendingRecipient);
    let p = merchant.pending_recipient.extract();
    assert!(clock.timestamp_ms() >= p.effective_ms, ERecipientNotYetDue);
    let old = merchant.recipient;
    merchant.recipient = p.recipient;
    event::emit(RecipientChanged { merchant_id: object::id(merchant), old, new: p.recipient });
}

/// The proposed recipient and when it can take effect, if there is one.
public fun pending_recipient(merchant: &Merchant): Option<PendingRecipient> { merchant.pending_recipient }

// ── Test-only helpers ────────────────────────────────────────────────────────

#[test_only]
/// The merchant a cap belongs to.
public fun merchant_id_of(cap: &MerchantCap): ID { cap.merchant_id }

#[test_only]
/// Run `init` in a test scenario, as publish does.
public fun init_for_testing(ctx: &mut TxContext) { init(ctx) }

#[test_only]
/// Build a `RecipientProposed` event value, to compare with the emitted one.
public fun recipient_proposed_for_testing(merchant_id: ID, current: address, proposed: address, effective_ms: u64): RecipientProposed {
    RecipientProposed { merchant_id, current, proposed, effective_ms }
}

#[test_only]
/// Build a `RecipientChanged` event value, to compare with the emitted one.
public fun recipient_changed_for_testing(merchant_id: ID, old: address, new: address): RecipientChanged {
    RecipientChanged { merchant_id, old, new }
}

#[test_only]
/// Build a `QuoteKeyChanged` event value, to compare with the emitted one.
public fun quote_key_changed_for_testing(merchant_id: ID, old_key: vector<u8>, new_key: vector<u8>): QuoteKeyChanged {
    QuoteKeyChanged { merchant_id, old_key, new_key }
}

#[test_only]
/// Build an `AcceptedChanged` event value for coin type `T`, to compare with the emitted one.
public fun accepted_changed_for_testing<T>(merchant_id: ID, min_per_unit: Option<u64>): AcceptedChanged {
    AcceptedChanged { merchant_id, coin_type: type_name::with_defining_ids<T>().into_string(), min_per_unit }
}

#[test_only]
/// Force a merchant's version (simulates a merchant left at another package version).
public fun set_version_for_testing(merchant: &mut Merchant, version: u64) { merchant.version = version; }

#[test_only]
/// Delete a `MerchantCap`, so a test does not leave a value without `drop` behind.
public fun destroy_cap_for_testing(cap: MerchantCap) {
    let MerchantCap { id, merchant_id: _ } = cap;
    id.delete();
}
