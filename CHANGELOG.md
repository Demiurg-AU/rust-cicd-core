# Changelog

Notable changes per release. Each release's verification is in [docs/ROADMAP.md](docs/ROADMAP.md).

## Unreleased

- Preflight: a missing tool is named before any gate runs (`PREFLIGHT missing: ...`), canary C110 (#83).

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
