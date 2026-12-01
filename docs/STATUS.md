# rust-cicd-core — status on one page

Updated 2026-11-30, main `0b17ea9` (153 checks, 110 canaries after #83). History and evidence: [ROADMAP](ROADMAP.md). How to run: [Quick Start](QUICKSTART.md).

## What it is

Strict checks for a small pure-Rust library, run locally or in your own GitHub Actions from one command. Every check
has a planted-bug canary that must fail for the stated reason, so a check that stops working fails the run.

## Released

| Release | Commit | Verified |
|---|---|---|
| v0.3.1 (latest) | `867113d` | release run, consumer check, #78 acceptance in a separate repository ([ROADMAP](ROADMAP.md)) |
| v0.3.0 | `c6c825c` | release run, consumer check, clean-user Quick Start on the tag |

Erratum: the v0.3.1 SBOM says `0.3.0` (Cargo.toml was not bumped). The binary and its provenance are unaffected.

## What a PASS means today

| Guarantee | Evidence |
|---|---|
| Merged only with 9 required checks from GitHub Actions, no bypass actor | ruleset snapshot + T3 |
| Pipeline changes merged only with the owner's K1 signature | live BLOCK/ACCEPT on #59, every pipeline PR since |
| On the crate: fmt, clippy, panic lints, no `unsafe`, release-mode tests, mutation testing, deny/audit/vet, jailed builds | 153 checks, 110 canaries (main) |
| Catches regressions plain `fmt + clippy + test` misses | E-1: 9 of 9 seeded classes the minimal CI misses 6 of (test removal, panic path, `unsafe`, forks, dependencies). E-11: on 60 generated behaviour changes, 57 vs 58 for the minimal CI, none caught only by the template; the one it missed is fixed in #93 ([E-11](experiments/regression-corpus.md)) |
| Releases reproducible and attested | build = rebuild digest, SLSA provenance, SBOM, consumer refusals |

## Open (work)

1. Release version gate (C111) and main at 0.3.2: PR [#93](https://github.com/Demiurg-AU/rust-cicd-core/pull/93).
2. #82: a mutant's verdict can depend on unseeded random tests (humantime `date.rs:311:16`, caught in about 69 % of runs).
3. Sandbox keeps the parent of `GITHUB_WORKSPACE` visible; on a self-hosted runner with another layout a decoy socket is
   reachable. GitHub-hosted runners are not affected. Fix (C112) in [#93](https://github.com/Demiurg-AU/rust-cicd-core/pull/93).
4. Mutation testing on PRs runs on the whole crate. Plain `cargo-mutants --in-diff` was tested and rejected: it lets a
   test-deleting PR (E-1 R4) pass ([E-12](experiments/in-diff.md)).
5. Results are `results.tsv` only: no SARIF for GitHub code scanning, no JSON. Added in [#93](https://github.com/Demiurg-AU/rust-cicd-core/pull/93).
6. E-11 (60 generated regressions): no extra catches over the minimal CI for constant/arm changes; June 31 and
   September 31 slip past both (humantime has no 30-day-month test; cargo-mutants does not mutate literals).
7. OSPS Baseline mapped ([osps-baseline.md](osps-baseline.md)): open documentation items and owner decisions listed there.

## Accepted residual risks

19 threat rows are PARTIAL with the owner's written acceptance (#63, closed): single maintainer (SLSA-B), panics clippy
cannot see (CODE-1), the same VM runs code and judge (CI-9), fuzzing as a time-bounded search (CI-8), and others.

## Owner actions pending

- Decisions listed in [osps-baseline.md](osps-baseline.md) (DCO, CodeQL as a required check, `LICENSE` naming, VEX, MFA).
- Add the erratum to the v0.3.1 release notes (release edits are refused from agent sessions).
- K1 signatures on pipeline PRs as they become ready.

## Next step

Merge #93 (release version gate, sandbox scope, SARIF/JSON), then the owner's decision on #82, then a larger seeded
regression corpus.
