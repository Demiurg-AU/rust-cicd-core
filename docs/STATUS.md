# rust-cicd-core — status on one page

Updated 2026-12-22, main `f657114` (307 canaries); latest release v0.3.2 = `7e8e109` (121 canaries). Not yet released:
S1j, the Codex `null` receipt rule and the action bumps (CHANGELOG, Unreleased). History and evidence:
[ROADMAP](ROADMAP.md). Changes: [CHANGELOG](../CHANGELOG.md). How to run: [Quick Start](QUICKSTART.md).

## What it is

Strict checks for a small pure-Rust library, run locally or in your own GitHub Actions from one command. Every check
has a planted-bug canary that must fail for the stated reason, so a check that stops working fails the run.

## Released

| Release | Commit | Verified |
|---|---|---|
| v0.3.2 (latest) | `7e8e109` | release run (build, independent rebuild, signed gate evidence, verify before publish); consumer download: `SHA256SUMS` OK, SBOM says 0.3.2, provenance and SBOM attestations present |
| v0.3.1 | `867113d` | release run, consumer check, #78 acceptance in a separate repository ([ROADMAP](ROADMAP.md)) |
| v0.3.0 | `c6c825c` | release run, consumer check, clean-user Quick Start on the tag |

Erratum: the v0.3.1 SBOM says `0.3.0` (Cargo.toml was not bumped). The binary and its provenance are unaffected. Since
v0.3.2 the release gate refuses a tag that differs from the package version (C111).

## What a PASS means today

| Guarantee | Evidence |
|---|---|
| Merged only with 9 required checks from GitHub Actions, no bypass actor | ruleset snapshot + T3 (it caught the temporary ruleset change of 2026-12-01) |
| Pipeline changes merged only with the owner's K1 signature | live BLOCK/ACCEPT on #59, every pipeline PR since |
| Every PR reviewed by Codex, or, when Codex cannot run, by the owner's `merge-without-codex` signature | #97 (C114–C121, A5); used for #93, #91, #98, #99, #92, #95, #100 |
| A Codex review that ends with state `null` counts as clean only with Codex's own "no major issues" receipt for that head and no Codex comment on it | #108 (A6, C301–C306); used for #102 |
| On the crate: fmt, clippy, panic lints, no `unsafe`, release-mode tests including benches, mutation testing, deny/audit/vet, jailed builds | 121 canaries at v0.3.2; C113 added after E-11 |
| Tests draw no unseeded randomness (S1j), so a mutation verdict does not depend on the run | #102 (C122–C300, C307, M2); the pilot crate's random tests are seeded; issue #82 closed |
| Catches regressions plain `fmt + clippy + test` misses | E-1: 9 seeded classes, the minimal CI misses 6 (test removal, panic path, `unsafe`, forks, dependencies). E-11: 60 generated behaviour changes, 57 vs 58 for the minimal CI, none caught only by the template; the one it missed is fixed (C113) |
| Releases reproducible and attested, version checked | build = rebuild digest, SLSA provenance, SBOM, tag = `Cargo.toml` version (C111) |
| Machine-readable results | `report.json` and `report.sarif` sealed with every run's evidence |

## Open (work)

1. June 31 and September 31 slip past humantime's tests and every gate (E-11 G064, G085): a test for 30-day months in
   the pilot crate; cargo-mutants does not mutate literals.
2. OSPS Baseline: issue template (DO-02.01) and the open owner decisions in [osps-baseline.md](osps-baseline.md).
3. Release v0.3.3 with the unreleased changes: `Cargo.toml` to 0.3.3 in a PR (C111 refuses a tag that differs), then
   the owner pushes the tag.

## Accepted residual risks

19 threat rows are PARTIAL with the owner's written acceptance (#63, closed): single maintainer (SLSA-B), panics clippy
cannot see (CODE-1), the same VM runs code and judge (CI-9), fuzzing as a time-bounded search (CI-8), and others. With
the Codex fallback, the owner is the only reviewer of a head Codex could not review.

## Owner actions pending

- Add the erratum to the v0.3.1 release notes (release edits are refused from agent sessions).
- K1 signatures on pipeline PRs as they become ready; the tag for v0.3.3.
- Decisions listed in [osps-baseline.md](osps-baseline.md) (DCO, CodeQL as a required check, `LICENSE` naming, VEX, MFA).
