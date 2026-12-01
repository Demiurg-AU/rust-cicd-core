# Experiment E-10: Rust 1.100.0 vs 1.100.1 (RCC-RUST-11001-COMPAT)

Run 2026-11-30 (16:47 UTC, controls 17:40 UTC), local WSL2. Compatibility check, not a gate: no gate, registry or
canary changed. The classification (FAIL only on 1.100.0 = fixed regression confirmed; FAIL only on 1.100.1 =
suspected new regression; FAIL on both = diagnose; PASS on both = corpus compatible, not a reproduction) was fixed in
the task statement before the run; it was not committed to the repository before the run.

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
| Not run | fuzzing (excluded by the task), paid APIs. Full `ci-local.sh` refuses a compiler other than the pin (S0b), so it ran once, after the pin moved (Follow-up) |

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

### Controls: the reproducer on every toolchain this repository touches

| Toolchain | rustc | R1 | Role |
|---|---|---|---|
| `1.99.0` | `b940084d7` | PASS | last release before the regression |
| `1.100.0` | `0ef1bc386` | **FAIL** (E0277 ×2) | the old pin |
| `1.100.1` | `20ddd0171` | PASS | the new pin |
| `nightly-2026-11-15` | `5f4effd57` (1.102.0-nightly) | **FAIL** (E0277 ×2) | the fuzz pin (`fuzz.yml`, `scripts/pilot.sh`) |

PASS → FAIL → PASS across 1.99.0 / 1.100.0 / 1.100.1 is the regression window of #166229. Upstream fixed `main` by
the revert rust-lang/rust#166340 (merged 2026-11-24), so nightlies built after that date no longer carry it; the fuzz
pin predates it (`evidence/e10/controls/`).

### Applicability of the corpus

`controls/pattern-scan.txt`: neither crate has any `impl … Iterator for`; humantime's only `Deref` impls
(`wrapper.rs:67`, `:105`, `Duration`/`Timestamp`) carry no `Iterator` impl. The trigger of #166229 (an `Iterator`
impl bounded through `<Self as Deref>::Target` that overrides `nth`/`nth_back`) is absent, so C1–H2 cannot witness
the regression in either direction; R1 is the only witness.

## Verdict

- R1: FAIL only on 1.100.0 → **confirmation of the fixed regression**: the official reproducer fails on 1.100.0 with
  exactly the reported diagnostic and compiles on 1.100.1.
- C1–C3, H1–H2: PASS on both → **compatible on the checked corpus**. Neither crate contains the affected pattern
  (no `Iterator` impl bounded through `Deref::Target`), so this corpus is not itself a witness of the regression;
  R1 is.
- Overall **PASS**: 1.100.1 introduces no failure on the checked corpus and fixes #166229.
- Failure mode of the regression: valid code is *rejected* at compile time (E0277). It cannot make a gate pass on
  wrong code; on an affected crate it fails loudly. This bounds the risk of the fuzz pin (nightly-2026-11-15): the
  fuzz targets build today, and a future target with the pattern would fail to build, not pass silently.

## What the PASS rests on (minimal assumptions)

| # | Assumption | Status |
|---|---|---|
| A1 | The reproducer is the upstream one | verified: extracted verbatim from the issue JSON, SHA-256 recorded |
| A2 | Each run used the toolchain it names | verified: `rustc -vV` per toolchain in `env.txt`; S0b line in the ci-local run |
| A3 | Same source and lockfile on both sides | verified: HEAD, clean tree, lock hashes before = after (`env.txt`) |
| A4 | The FAIL is #166229, not another error | verified: same code, same lines (39:5, 51:5), and 1.99.0 passes |
| A5 | The corpus could have shown the regression | **false** (pattern absent): only R1 witnesses it |
| A6 | rustup toolchains are authentic | trusted: rustup's signed channel manifests (as for every gate) |

## Follow-up

Owner approved (2026-11-30) moving the pin to 1.100.1: `rust-toolchain.toml`, every workflow `toolchain:` /
`RUSTUP_TOOLCHAIN`, `docs/QUICKSTART.md` and the pilot README, in the same change as this record. S0b then requires
rustc 1.100.1. Older records keep the version they were measured with.

`scripts/ci-local.sh` on that tree with rustc 1.100.1 (live policy from `scripts/fetch-policy.sh`): **197/197 PASS**,
S0b included. A first run without the live policy failed only T3 ("live policy unavailable") and T1 after it.

Fuzz pin, next change: `nightly-2026-11-15` → `nightly-2026-11-26` (`6c709eb42`, built after the revert
rust-lang/rust#166340): the reproducer passes on it (`controls/R1.nightly-2026-11-26.log`) and the fuzz target
`checked_add` builds. Not changed by these records: the local default `stable` of the run machine (1.100.0).

### Checklist for the next pin move

1. Primary source: the version's section in `RELEASES.md` and the issues it links; take reproducers verbatim.
2. Window: reproducer on the previous release, the old pin, the new pin, and the fuzz nightly.
   Keep each upstream reproducer as `docs/experiments/evidence/<id>/repro-<issue>.rs`: `scripts/toolchain-watch.sh`
   (weekly, advisory) compiles every such file on stable and beta from then on.
3. Corpus: same SHA and `Cargo.lock`, `RUSTUP_TOOLCHAIN` per call, `--locked --offline`; scan the corpus for the trigger.
4. Move every pin site together: `git grep -n '"<old>"' -- rust-toolchain.toml .github docs/QUICKSTART.md pilots/*/README.md`.
5. `ci-local.sh` on the moved tree with `EXT_RULES`/`EXT_RULESETS` from `scripts/fetch-policy.sh`.
6. Finish every push first, then K1: the owner's signature binds the head commit.

## Evidence

`evidence/e10/`: `run.sh` (harness), `RELEASES-1.100.1-excerpt.md`, `issue-166229.json`, `repro-166229.rs`,
`out/` (`env.txt`, `results.tsv`, one log per case and toolchain, `SHA256SUMS`), `controls/` (`R1-matrix.tsv`, one
log per toolchain, `pattern-scan.txt`). Local paths are redacted: `$W` = the run's workspace, `$HOME` = the home
directory; nothing else in the outputs was changed.
