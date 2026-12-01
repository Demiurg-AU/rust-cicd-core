# Maintainers and access

People and accounts with access to sensitive resources of this repository, and what each may do.

| Account | Role | Access | Responsibilities |
|---|---|---|---|
| `Demiurg-AU` | owner, sole human maintainer | admin | Holds the K1 signing key (`~/.ssh/rcc-approval`, never in an agent environment); signs pipeline changes; pushes release tags; decides accepted risks ([#63](https://github.com/Demiurg-AU/rust-cicd-core/issues/63)); edits rulesets and releases |
| `demiurg-au-rcc-agent` | AI agent account | write, no admin, no maintain ([witness in #63](https://github.com/Demiurg-AU/rust-cicd-core/issues/63)) | Opens and updates PRs, runs experiments, records evidence; cannot sign K1, push tags to protected refs, or change rulesets |
| `chatgpt-codex-connector[bot]` | AI reviewer | GitHub App | Reviews every PR head; an open finding blocks `agent-pr-policy` |
| `dependabot[bot]` | dependency updates | GitHub App | Opens pin-bump PRs; they need CI, review and K1 like any pipeline change |

Agent sessions may also run under the owner's account when the owner explicitly asks for it. Such a session has
admin rights, so the CI-7 residual (an agent able to change rulesets) is open again while it runs; required checks,
K1 and the empty bypass list still apply to every merge. Recorded 2026-11-30.

One human maintainer means no non-author human review (SLSA-B, OSPS-QA-07.01): accepted by the owner in #63.
