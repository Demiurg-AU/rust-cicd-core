# Policies

Written down from what the pipeline already enforces, so each rule has a gate behind it. Changing a rule means
changing the gate (a pipeline path: Codex review and the owner's K1 signature). OSPS mapping:
[osps-baseline.md](osps-baseline.md).

## Dependencies (DO-06.01, VM-05.01–05.03)

- **Sources:** crates.io only. Unknown registries and git dependencies are refused (`deny.toml` `[sources]`, S2a).
- **Licences:** MIT, Apache-2.0, Unicode-3.0 only (`deny.toml` `[licenses]`, S2a).
- **Versions:** `Cargo.lock` is committed and every build uses `--locked`; wildcard versions are refused.
- **Known vulnerabilities:** zero tolerated. Any RustSec advisory against a locked dependency fails S2a
  (`cargo deny`, `ignore = []`) and S2b (`cargo audit`), so neither a PR nor a release can proceed with one. An
  exception needs an entry in `deny.toml` `ignore` with the reason: a pipeline change.
- **Review of new code:** every dependency is audited or imported from a trusted audit set (`supply-chain/`, S2c
  `cargo vet`).
- **Choosing a new dependency:** prefer none; otherwise a maintained crate with the licences above, no `build.rs`
  network access, and an existing `cargo vet` audit. Updates come through Dependabot PRs under the same checks.

## Static analysis (VM-06.01, VM-06.02)

- **Blocking:** `cargo clippy -D warnings` (S1b), panic lints (S1e), no `unsafe` (S1i), fmt (S1a). Any finding fails
  the PR.
- **Reported:** CodeQL (Rust and Actions) and zizmor run on every PR; CodeQL is not a required check.
- **Proposed, owner to confirm:** a CodeQL alert of severity high or critical is fixed before the next release; others
  within 90 days or dismissed with a written reason.

## Secrets (BR-07.02)

- The workflows use no repository secrets; they use only the short-lived `GITHUB_TOKEN` with the least permissions
  per job (`permissions: {}` at the top of every workflow).
- Secret scanning and push protection are on. A pushed secret is treated as leaked: revoke it first, then remove it.
- K1 approval keys live only on the owner's machine (`~/.ssh/rcc-approval`); the repository holds the public half
  (`.github/k1-allowed-signers`). Changing that file is a pipeline change, so it needs a valid K1 signature itself.
- Code under test runs with no access to the host environment, home directory or sockets (CI-9).

## Support (DO-04.01, DO-05.01)

- Only `main` is supported ([SECURITY.md](../SECURITY.md)). Fixes ship in the next release; releases get no
  backports.
- Security reports: private vulnerability reporting, acknowledged within 7 days.
