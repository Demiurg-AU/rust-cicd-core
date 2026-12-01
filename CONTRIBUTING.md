# Contributing

rust-cicd-core accepts public contributions as pull requests against `main`. Questions and proposals go to
[issues](https://github.com/Demiurg-AU/rust-cicd-core/issues). Security reports go through [SECURITY.md](SECURITY.md),
never a public issue.

## What a change needs before it merges

- **The 9 required checks pass** on the PR head, all from GitHub Actions: core, base judge, spec epoch, claims, kani,
  fuzz, zizmor, fixture evidence coverage, agent-pr-policy. `main` has no bypass actor, and the branch must be up to date.
- **A Codex review on the exact head** with no open finding (`agent-pr-policy` checks it).
- **A pipeline change needs the owner's K1 signature** ([docs/k1-owner-approval.md](docs/k1-owner-approval.md)).
  Pipeline paths: `.github/`, `scripts/`, the registries (`threat-model.tsv`, `ext-controls.tsv`, `claims.tsv`,
  `assumptions.tsv`, `proof-map.tsv`, `kani-*.tsv`, `spec-*`, `mutants-exclusions.tsv`, `fuzz/*.tsv`),
  `ruleset-snapshot.json`, `deny.toml`, `supply-chain/`, the toolchain and lint configuration files.

## What a good change contains

- **A new or changed gate has a canary** in `scripts/ci-local.sh` that must fail for the stated reason, and a row in
  `threat-model.tsv` that names it. A canary that fails for another reason is `FAIL_WRONG_REASON`, not a pass.
- **A claim of improvement has a witness:** a CI run, a local run with its command and output, or a pre-registered
  experiment in `docs/experiments/` (registration commit before the runs). No witness, no close.
- **Tests come with behaviour changes.** Run the same checks locally first:
  `bash scripts/ci-local.sh` in this repository, or `EXT_OFFLINE=1 bash scripts/pilot.sh pilots/humantime 3a`
  for the external-crate path ([docs/QUICKSTART.md](docs/QUICKSTART.md)).
- **Never weaken a check to get a PASS.** Optimise how a result is reached, not what it requires.
- **Changelog:** add a line under "Unreleased" in [CHANGELOG.md](CHANGELOG.md).

## Licence of contributions

Contributions are dual-licensed under Apache-2.0 and MIT like the rest of the repository (`LICENSE-APACHE`,
`LICENSE-MIT`). A Developer Certificate of Origin sign-off is not required at present; see
[docs/osps-baseline.md](docs/osps-baseline.md) (OSPS-LE-01.01).
