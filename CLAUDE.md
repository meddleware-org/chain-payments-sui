# CLAUDE.md — chain-payments-sui

The Sui Move package of Chain Payments (ADR-0011 in the operator's workspace; this repository carries no operator data):
merchants, exact quoted payments with in-transaction change, and an optional prepaid-period ledger. One module,
`sources/chain_payments.move`; its header comment is the design.

## Invariants

- **The quote message is a contract with the service.** `quote_message` (the domain tag `chain-payments:quote:v1`, then the
  BCS of each field in order) must match what the Chain Payments service signs. `scripts/gen-test-vectors.py` writes the
  shared vectors (`tests/vectors.json`, `tests/vectors.move`) with a fixed TEST key; CI fails if they drift. Changing the
  message is a new domain tag and a coordinated service release.
- **Exact take, change back.** `pay` never keeps more than the quoted amount and never holds funds.
- **A leaked quote key is bounded** by the per-coin minimum per unit; keep those minimums meaningful.
- **Hard ceilings:** 120 units per payment, 120 average months ahead.
- **Coverage stays at 100%** (`sui move test --coverage`, then `sui move coverage summary`).

## Commands

```bash
sui move build --build-env testnet --lint --warnings-are-errors
sui move test --build-env testnet --coverage && sui move coverage summary   # 47 tests; every module must report 100 %
python3 -I scripts/gen-test-vectors.py      # after changing the message or the test merchant
bash scripts/publish.sh testnet             # active env must be testnet; records deployments.json
QUOTE_PUBLIC_KEY=<hex> MERCHANT_RECIPIENT=0x… SUI_MIN_PER_UNIT=… bash scripts/publish.sh testnet --create-merchant
```

Release: this package is published to the chain by `scripts/publish.sh` (a fresh package each time, its UpgradeCap burned); there is no npm package.
Commit messages: one short line, no body, no trailer.

## Gotchas

- **The test module's bytecode moves with its line numbers.** Move's bare `assert!(cond)` (no error constant) encodes the source line in its abort code, so adding or removing lines in `tests/chain_payments_tests.move` changes `chain_payments_tests.mv`. A documentation pass must leave `build/chain_payments/bytecode_modules/chain_payments.mv` (the package) byte-identical; compare that one.
- **`tests/vectors.move` and `tests/vectors.json` are generated** by `scripts/gen-test-vectors.py` (a fixed TEST key; ed25519 is deterministic). Edit the generator, regenerate, commit both; CI regenerates and fails on any difference. The service keeps a copy of `vectors.json` that CI compares with this one.
- **The module's `VERSION` (1), `Move.toml` (`version = "0.0.1"`) and the changelog's release numbers are separate.** Only `VERSION` gates anything on chain.
- **A release is a fresh package**: its UpgradeCap is burned, so a fix is a new package, new merchants on it and a service and client pinned to the new ids (`chain-payments-client`'s `SUI_PACKAGES`).
- **`build/`, `traces/` and `.coverage_map.mvcov` are local files** (ignored); `Published.toml` is committed and written by Sui.
- **The scripts never switch the active Sui env.** They refuse unless it already is the target network, and mainnet needs `MAINNET_CONFIRM=1` and `EXPECTED_SIGNER`.

## Documentation rules (workspace documentation standard, D144)

Every module, struct, function, constant and error code has a `///` doc comment, and line comments say why. `node scripts/check-docs.mjs --report chain-payments-sui` (in the workspace repository) is the gate. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Related

- The audit: [`docs/audit/chain-payments-sui-audit.md`](docs/audit/chain-payments-sui-audit.md); custody: [`CUSTODY.md`](CUSTODY.md); how to propose a change: [`CONTRIBUTING.md`](CONTRIBUTING.md).
- Consumers: `chain-payments-service` (signs the quotes; keeps a copy of the vectors) and `chain-payments-client` (builds the `pay<T>` transaction and pins this package's ids).
