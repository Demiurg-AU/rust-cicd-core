# Experiment E-10: Rust 1.100.0 vs 1.100.1 (RCC-RUST-11001-COMPAT)

Run 2026-11-30 (16:47 UTC), local WSL2. Compatibility check, not a gate: no gate, registry or toolchain pin changed.

## Primary source (checked before the run)

- `RELEASES.md` of rust-lang/rust (stable), section `Version 1.100.1 (2026-11-27)`: "library: fix regression where
  some types were not inferred as having `Iterator` impls" → [rust-lang/rust#166229](https://github.com/rust-lang/rust/issues/166229).
- #166229 (closed 2026-11-28, labels `regression-from-stable-to-stable`, `A-iterators`, `S-has-bisection`): E0277
  "is not an iterator" when an impl bounded on `<Self as Deref>::Target: Iterator` overrides `nth`/`nth_back`
  (breaks objc2 0.4.1); bisected to rust-lang/rust#156216 (unstable `const` `Iterator`). The issue's minimal
  reproducer, taken verbatim, is `evidence/e10/repro-166229.rs` (SHA-256 `95b0b65a…a307a33e`).

## Subject

| Item | Value |
|---|---|
| Baseline | rust-cicd-core `v0.3.1` = `867113d815816e6d61b4d0e3559e51ad0686ed4d` (latest release), clean tree, `Cargo.lock` `a90de5be…0f295a5b` |
| Pilot crate | humantime `76af4738e7ddbab884b68c46ee82a0810adc3506` with `pilots/humantime/overlay/Cargo.lock` `791f7171…0a980a9e` |
| Toolchains | `1.100.0` (`0ef1bc386`, the repository pin) and `1.100.1` (`20ddd0171`), chosen per call by `RUSTUP_TOOLCHAIN`, separate target dirs, `cargo --locked --offline` |
| Unchanged | default toolchain (`stable`, before and after), `rust-toolchain.toml`, both lockfiles (hashes before = after) |
| Not run | fuzzing (excluded by the task), full `ci-local.sh` (its S0b correctly refuses a compiler other than the pin), paid APIs |

## Results

| Case | 1.100.0 | 1.100.1 |
|---|---|---|
| R1 upstream reproducer `rustc --edition 2021 --crate-type lib` | **FAIL** E0277 ×2 at `repro-166229.rs:39:5` (`nth`), `:51:5` (`nth_back`) — identical to the issue | **PASS** |
| C1 rust-cicd-core `cargo build --all-targets` | PASS | PASS |
| C2 rust-cicd-core `cargo test` (3 tests: 2 unit + 1 integration) | PASS | PASS |
| C3 rust-cicd-core `cargo clippy --all-targets -D warnings` | PASS (0 warnings) | PASS (0 warnings) |
| H1 humantime `cargo test` (55 tests: 38 + 12 + 5) | PASS | PASS |
| H2 humantime `cargo clippy --all-targets` | PASS (0 warnings) | PASS (0 warnings) |

Test counts are the same on both toolchains (`evidence/e10/out/test-results-summary.txt`).

## Verdict

- R1: FAIL only on 1.100.0 → **confirmation of the fixed regression**: the official reproducer fails on 1.100.0 with
  exactly the reported diagnostic and compiles on 1.100.1.
- C1–C3, H1–H2: PASS on both → **compatible on the checked corpus**. Neither crate contains the affected pattern
  (no `Iterator` impl bounded through `Deref::Target`), so this corpus is not itself a witness of the regression;
  R1 is.
- Overall **PASS**: 1.100.1 introduces no failure on the checked corpus and fixes #166229.

## Follow-up

Owner approved (2026-11-30) moving the pin to 1.100.1: `rust-toolchain.toml`, every workflow `toolchain:` /
`RUSTUP_TOOLCHAIN`, `docs/QUICKSTART.md` and the pilot README, in the same change as this record. S0b then requires
rustc 1.100.1. Older records keep the version they were measured with.

## Evidence

`evidence/e10/`: `run.sh` (harness), `RELEASES-1.100.1-excerpt.md`, `issue-166229.json`, `repro-166229.rs`,
`out/` (`env.txt`, `results.tsv`, one log per case and toolchain, `SHA256SUMS`).
