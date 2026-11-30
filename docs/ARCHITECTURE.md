# Architecture

One page of who acts, what runs, and what decides. For how to run it: [QUICKSTART](QUICKSTART.md). For what can
go wrong: [`threat-model.tsv`](../threat-model.tsv). OSPS SA-01.01.

## Actors

| Actor | Can | Cannot |
|---|---|---|
| Owner (`Demiurg-AU`) | merge, tag, release, sign K1 approvals, change rulesets | push to `main` past the required checks (no bypass actor) |
| Agent account (`demiurg-au-rcc-agent`) | push branches, open PRs, comment | merge without the 9 checks, Codex review on the exact head, and the owner's K1 signature for pipeline paths |
| Codex (connector bot) | review a PR head | approve or merge |
| Dependabot | open dependency PRs | merge (same checks as everyone) |
| GitHub Actions | run the workflows below with `permissions: {}` by default | write to the repository except where a job asks for it (release, SARIF upload) |

## What runs

```
PR / push ──► ci.yml ──► scripts/ci-local.sh  (gates S0–S2, canaries C1–C112, registries T1–T3)
          │              └─► sandbox.sh (bubblewrap: no network, no sockets, read-only host) for every build/test
          ├─► base-judge  the base branch's judge files run against the PR's code (a PR cannot weaken its own judge)
          ├─► spec-epoch, fuzz, kani, codeql, zizmor, scorecard
          └─► agent-pr-policy.yml ──► agent-pr-policy.sh  (Codex on head; K1 signature for pipeline paths)
tag v* ───► release.yml ──► release-source-check.sh (tag on main, version = Cargo.toml) ──► build, rebuild, compare
                            ──► SLSA provenance + CycloneDX SBOM attestations, SHA256SUMS
caller repo ─► check-crate.yml (reusable) ──► check-crate-run.sh ──► pilot.sh ──► ci-local.sh on the caller's crate
```

## What decides

- **A gate** is one `run <id> ...` line in `ci-local.sh`. It writes one row to `results.tsv` (`PASS` or `FAIL`).
- **A canary** plants a known defect and must fail *for the stated reason* (regex on its log). A gate whose canary
  passes is broken, and the run fails.
- **The judge** (`witness_check`, `seal_evidence`) checks that every expected gate ran and passed, then writes
  `SHA256SUMS` over the logs, `results.tsv`, `report.json` and `report.sarif`. A run with any failed gate is not sealed.
- **The threat model** (`threat-model.tsv`) names, for each threat, the gates and canaries that control it. T1 fails
  if a named gate is missing or failed; T2 fails if a registry entry is orphaned.
- **Merge** needs the 9 required checks from GitHub Actions (ruleset `main-protection`, snapshot checked by T3).

## Trust boundaries

| Boundary | Enforced by | Residual (accepted, #63) |
|---|---|---|
| Code under test ↔ judge and host | bubblewrap jail (CI-9, C28–C35, C107–C112) | same VM runs code and judge |
| PR ↔ its own checks | base-judge (judge files from the base) | — |
| Agent ↔ pipeline | K1 owner signature over repo, PR, head, base, policy, expiry, nonce | sessions under the owner account (CI-7) |
| Release ↔ consumer | attestations, `gh attestation verify` ([verify-release](verify-release.md)) | single maintainer (SLSA-B) |
| Caller config ↔ template | `pilot.env` parsed as data, never sourced | — |
