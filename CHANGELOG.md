# Changelog

## 0.0.3 — 2026-11-27 (documentation, tooling and tests; no package change)

- The package on testnet (`0x610cf31f…6af2`, UpgradeCap burned) is unchanged and is still the release: this source builds to the same bytecode as the commit it was published from (`sui move build`, module hash `2bd7ba14f3bdb803` at both, `sui` 1.81.0, checked 2026-11-27), so no new package was published. A source change would be a fresh package.

- Documentation: every file is annotated line by line and has a header (every declaration of the module, its tests and the generated vector module has a doc comment; the generator writes the vector module's comments); `CONTRIBUTING.md` added; README Development section; CLAUDE.md Gotchas and Related. The README says the platform fee comes out of the quoted amount. The compiled package module is byte-identical.

- `CUSTODY.md`, `scripts/transfer-authority.sh` (PlatformAdminCap and chosen MerchantCaps to a verified multisig) and
  `scripts/multisig-address.sh`; rehearsed on testnet with a multisig-signed admin call.
- Ten negative quote vectors (`negative` in tests/vectors.json): the basic quote's signature with each field changed, and
  a truncated signature; `every_negative_vector_fails_verification` checks them all.

## 0.0.2 — 2026-11-17 (testnet package `0x610cf31f…6af2`, published fresh with its UpgradeCap burned)
- Platform fee: `pay<T>` takes the shared `PlatformConfig` (its first argument) and sends 0.2 % of the quoted amount,
  rounded down, to the platform treasury; the merchant's recipient gets the rest and the payer still pays exactly the
  quote. `PlatformAdminCap` sets the rate (at most 1 %, `EFeeTooHigh` = 21) and the treasury (never zero), each emitting
  `PlatformConfigChanged`. `Paid` gains `platform_fee`. `publish.sh` records both objects and takes `PLATFORM_TREASURY`.
- Release policy: every release is a fresh package whose UpgradeCap is burned. `publish.sh` burns it on mainnet as part of
  publishing (typed `BURN`) and offers `--burn-upgrade-cap` elsewhere; the burn is recorded only once the cap is gone.
- Typed governance events with old and new values (`RecipientProposed`, `RecipientProposalCancelled`, `RecipientChanged`,
  `QuoteKeyChanged`, `AcceptedChanged`, `PausedChanged`, `LimitsChanged`) replace `MerchantUpdated`.
- `set_accepted` refuses a zero minimum (`EZeroMinimum` = 20).
- `publish.sh localnet` works (a test publication with a throwaway pubfile) and every failed publish shows the CLI's error.
- `create_merchant` and `propose_recipient` refuse the zero address (`EBadRecipient` = 19). Ships with the next upgrade.
- `scripts/publish.sh`: CLI toolchain preflight against `Published.toml`, no publish over a recorded package without
  `REPLACE_PUBLISHED=1`, created objects read by their exact types, effects checked on every step, recipient and limits
  validated, the merchant recorded before its coins are accepted, resume commands printed.
- Dependabot keeps the workflow's pinned action SHAs current.
- Tests: every shared quote vector's message is checked against `quote_message`; zero-recipient tests.

## 0.0.1 — 2026-11-16

- First release: merchants, exact quoted payments in any accepted coin with change returned in the same transaction,
  the prepaid-period ledger, nonce pruning, governance with a two-day recipient delay. Published on testnet.
