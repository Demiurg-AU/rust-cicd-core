# Changelog

Notable changes per release. Each release's verification is in [docs/ROADMAP.md](docs/ROADMAP.md).

## Unreleased

## v0.3.3 — 2026-12-22 (`1d2acdd`)

- Version 0.3.3 in `Cargo.toml` (the release gate C111 requires the tag to match).
- S1j: tests may not draw unseeded randomness (`thread_rng`, `rand::random`, `from_entropy`, `OsRng`,
  `getrandom`, global `fastrand` calls, also through `use` aliases and glob imports); seeded generators pass.
  Canaries C122-C300, C307 and the look-alike control M2. The pilot crate's random tests are seeded. Owner
  decision (b) on #82 (#102).
- Agent PR policy: a Codex review that completes with state `null` counts as clean only with Codex's own "no major
  issues" receipt for that exact head and no Codex review or comment on it; review comments are matched by the commit
  they were written on. Canaries A6, C301-C306 (#108).
- Actions: codeql-action 4.39.5, zizmor-action 0.9.2, install-action 2.90.11 (#109, supersedes #103-#107).

## v0.3.2 — 2026-12-01

Security and correctness:
- Release version gate: a tag must name the package version in `Cargo.toml` at the tagged commit, canary C111 (#93).
  v0.3.1 shipped with version 0.3.0 in its SBOM; this cannot happen again.
- Sandbox: code under test sees `$GITHUB_WORKSPACE`, not its parent directory, canary C112 (#93).
- S1f runs bench targets too, without the `-q` that a `harness = false` bench takes as a name filter, canary C113
  (#93). Found by the E-11 regression corpus: one regression only a bench exercised had passed the template.
- Agent PR policy: when Codex cannot review a head (it reports `failed`), the owner can sign `merge-without-codex`
  for that exact head (at most 24 h); findings are never overridden, canaries C114-C121 and A5 (#97, #96).
- Preflight: a missing tool is named before any gate runs (`PREFLIGHT missing: ...`), canary C110 (#83).

Toolchain:
- Rust 1.100.1 pinned (S0b); E-10 compatibility check against 1.100.0 (#90).
- Fuzzing on nightly-2026-11-26, built after the upstream fix for the compiler regression (#98).
- Weekly advisory `toolchain-watch` of stable and beta, threat CI-17 (#99, #94).
- Actions: zizmor-action 0.9.1, scorecard-action 2.6.0, codeql-action 4.39.4 (#92).

Reports and documentation:
- Every run seals `report.json` and `report.sarif` (SARIF 2.1.0) with its evidence; optional code-scanning upload
  documented in the Quick Start (#93).
- OSPS Baseline mapping, ARCHITECTURE, POLICIES, CONTRIBUTING, MAINTAINERS, this changelog; E-11 regression corpus
  (template 57/60, minimal CI 58/60 before C113), E-12 (`--in-diff` rejected) (#91).
- K1 signing instructions take `k1-sign.sh` from the default branch, whatever branch the clone has checked out (#95).

## v0.3.1 — 2026-11-28 (`867113d`)

- Reusable workflow `check-crate.yml`: stage 3a in a third-party repository's GitHub Actions, template pinned by full
  SHA, caller configuration parsed as data and never executed, `contents: read` only (#80, #78).
- Mutation testing runs mutants in parallel, `nproc − 1` jobs within 1…3: S1d 39–54 % faster with the same
  per-mutant outcomes (experiment E-8, #81).
- Quick Start uses the verified v0.3.1 workflow (#84).
- Erratum: `Cargo.toml` still said 0.3.0, so the SBOM names `rust-cicd-core@0.3.0`; binary and provenance unaffected.

## v0.3.0 — 2026-11-27 (`c6c825c`)

- Public Quick Start, README head and product summary for external users (#77).
- Sandbox on WSL2: Windows drives and WSLg hidden in the jail (C107), host-drive sockets masked (C108), helpers
  exported to child shells (C109); install stops on a wrong SHA-256; `openssh-client` in the package list.
- Pilot registries come from the template; a crate without `supply-chain/` gets a report; one run at a time.

## v0.2.0 — 2026-11-26 (`c2ac27a`)

- All 9 required checks bound to GitHub Actions, no bypass actor; fuzzing on every PR and required (#66, #67).
- K1: pipeline changes need the owner's SSH-signed approval (#61, #62); base judge required (#60).
- Gates: S1f/S1g judge the shipped program (#46), S1h neutral mutant (#47), S2d semver profile with C106 (#69),
  cargo-vet (S2c), jail for code under test (#40, #44), Kani gate (#35), spec epochs and claim verdicts (#38).
- Consumer verification pins the release tag (#70); humantime pilot accepted (3a, 3b) with an independent oracle (#64, #72).

## v0.1.0 — 2026-11-17 (`8c4f96b`)

- First verified release: reproducible build, SLSA provenance and CycloneDX SBOM attested and checked before publishing.
