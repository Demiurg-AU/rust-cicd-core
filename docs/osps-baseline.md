# OpenSSF OSPS Baseline — mapping

Mapped 2026-11-30 against [OSPS Baseline 2026-08-28](https://baseline.openssf.org/versions/2026-08-28) (64 controls).
This is a self-assessment with the evidence for each row, **not a claim of conformance**. Status: MET (evidence named),
PARTIAL, GAP, OWNER (needs an owner decision or setting this repository cannot show), N/A.

## Level 1

| Control | Status | Evidence or gap |
|---|---|---|
| AC-01.01 MFA for sensitive resources | OWNER | an account setting; not visible from the repository |
| AC-02.01 new collaborators at least privilege | OWNER | agent account added as write, no admin ([#63](https://github.com/Demiurg-AU/rust-cicd-core/issues/63)); the default is a GitHub setting |
| AC-03.01 no direct commits to main | MET | ruleset `main-protection`, 9 required checks, no bypass actor (`ruleset-snapshot.json`, T3) |
| AC-03.02 main cannot be deleted | MET | ruleset `deletion` rule |
| BR-01.01 untrusted metadata sanitised | MET | workflows pass PR data through `env:`, zizmor in CI; `.rcc/pilot.env` parsed as data (#80) |
| BR-01.03 untrusted code cannot reach privileged credentials | MET | `permissions: {}` per workflow, `persist-credentials: false`, code under test jailed (CI-9) |
| BR-03.01 / 03.02 encrypted official and distribution channels | MET | GitHub over HTTPS; releases with Sigstore attestations |
| BR-07.01 no secrets in version control | MET | GitHub secret scanning and push protection enabled |
| DO-01.01 user guide | MET | [QUICKSTART.md](QUICKSTART.md) |
| DO-02.01 defect reporting guide | PARTIAL | issues are open, [CONTRIBUTING.md](../CONTRIBUTING.md) points to them; no issue template |
| GV-02.01 public discussion | MET | GitHub issues and PRs (Discussions are off) |
| GV-03.01 contribution process | MET | [CONTRIBUTING.md](../CONTRIBUTING.md) |
| LE-02.01 / 02.02 OSI licence | MET | Apache-2.0 OR MIT |
| LE-03.01 / 03.02 licence file | PARTIAL | `LICENSE-APACHE`, `LICENSE-MIT` at the root; the control names `LICENSE`, `COPYING` or `LICENSES/`; release assets carry no licence file |
| QA-01.01 / 01.02 public repo, public history | MET | public GitHub repository |
| QA-02.01 dependency list | MET | `Cargo.toml`, `Cargo.lock` |
| QA-04.01 list of codebases | MET | one repository; the pilot crate is a branch of it (`pilot/humantime-fixes`) |
| QA-05.01 / 05.02 no generated or unreviewable binaries | MET | no binaries tracked |
| VM-02.01 security contacts | MET | [SECURITY.md](../SECURITY.md) |

## Level 2

| Control | Status | Evidence or gap |
|---|---|---|
| AC-04.01 default-lowest CI permissions | MET | `permissions: {}` at the top of every workflow |
| BR-02.01 unique release version | PARTIAL | unique tags; v0.3.1 shipped with package version 0.3.0. Fixed by the tag/version gate (C111) |
| BR-04.01 release change log | MET | [CHANGELOG.md](../CHANGELOG.md) (added 2026-11-30); release notes carry the verification command only |
| BR-05.01 standardised dependency tooling | MET | Cargo, `--locked`; cargo-deny, cargo-audit, cargo-vet |
| BR-06.01 signed releases or signed manifest | MET | Sigstore provenance and SBOM attestations, `SHA256SUMS`; [verify-release.md](verify-release.md) |
| DO-06.01 dependency selection and tracking | MET | [POLICIES.md](POLICIES.md) backed by `deny.toml`, `supply-chain/`, S2a–S2c |
| DO-07.01 build instructions | MET | QUICKSTART step 1 (tools, versions, checksums) |
| GV-01.01 / 01.02 members with access, roles | MET | [MAINTAINERS.md](../MAINTAINERS.md) |
| GV-03.02 requirements for contributions | MET | [CONTRIBUTING.md](../CONTRIBUTING.md) |
| LE-01.01 contributors assert authorisation on every commit (DCO) | GAP / OWNER | no sign-off required |
| QA-03.01 status checks pass before merge | MET | 9 required checks, strict up-to-date |
| QA-06.01 automated tests before acceptance | MET | required checks run tests, mutation testing, canaries |
| SA-01.01 design documentation | MET | [ARCHITECTURE.md](ARCHITECTURE.md): actors, actions, trust boundaries |
| SA-02.01 external interfaces of released assets | PARTIAL | the binary is a demo; the real interface (`pilot.sh`, `check-crate.yml` inputs) is in QUICKSTART |
| SA-03.01 security assessment | MET | `threat-model.tsv` (35 rows), owner decisions in #63 |
| VM-01.01 CVD policy with timeframe | MET | SECURITY.md (7 / 14 / 30–90 days) |
| VM-03.01 private vulnerability reporting | MET | GitHub private vulnerability reporting enabled |
| VM-04.01 publish discovered vulnerabilities | MET | SECURITY.md: GitHub Security Advisories |

## Level 3

| Control | Status | Evidence or gap |
|---|---|---|
| AC-04.02 least privilege per job | MET | per-job `permissions`; the SARIF upload is a separate job with `security-events: write` |
| BR-01.04 trusted collaborator input validated | MET | K1 signature binds repo, PR, head, base, policy, expiry, nonce |
| BR-02.02 assets tied to the release id | PARTIAL | attestations bind assets to the tag; asset names carry no version |
| BR-07.02 secrets policy | MET | [POLICIES.md](POLICIES.md) (the workflows use no repository secrets) |
| DO-03.01 / 03.02 verify integrity and author identity | MET | [verify-release.md](verify-release.md): digest, provenance, signer workflow, tag |
| DO-04.01 / 05.01 support scope and end of security updates | MET | SECURITY.md, [POLICIES.md](POLICIES.md): only `main`, no backports |
| GV-04.01 review before escalated permissions | GAP / OWNER | no written policy |
| QA-02.02 SBOM with compiled assets | MET | CycloneDX SBOM attested with every release |
| QA-04.02 subprojects as strict | N/A | one repository |
| QA-06.02 when and how tests run | MET | CONTRIBUTING, QUICKSTART, `ci.yml` |
| QA-06.03 policy: major changes add tests | MET | CONTRIBUTING ("a new or changed gate has a canary") |
| QA-07.01 non-author human approval | GAP / OWNER | one maintainer; accepted (SLSA-B, #63) |
| SA-03.02 threat model and attack surface | MET | `threat-model.tsv`, canaries per threat |
| VM-04.02 VEX for non-affecting vulnerabilities | GAP | none |
| VM-05.01 / 05.02 SCA remediation threshold, before release | MET | [POLICIES.md](POLICIES.md): zero known advisories, enforced by S2a/S2b on every PR and release |
| VM-05.03 changes blocked on vulnerable or malicious dependencies | MET | S2a advisories, S2c cargo-vet, required |
| VM-06.01 SAST remediation threshold | PARTIAL | clippy findings block (written in [POLICIES.md](POLICIES.md)); CodeQL threshold proposed, owner to confirm |
| VM-06.02 changes blocked on security weaknesses | PARTIAL | clippy and panic lints block (required); CodeQL runs but is not a required check |

## Open items from this mapping

Done 2026-11-30: [ARCHITECTURE.md](ARCHITECTURE.md), [POLICIES.md](POLICIES.md) (DO-04/05/06, SA-01, BR-07.02, VM-05).
Still open: a defect-report issue template (DO-02.01; it lives under `.github/`, a pipeline path, so it needs K1).

Owner decisions: CodeQL remediation threshold (VM-06.01, proposed in POLICIES.md), DCO sign-off (LE-01.01), review before permission escalation (GV-04.01), CodeQL as a required check
(VM-06.02), `LICENSE` file naming (LE-03), VEX publishing (VM-04.02), MFA and default collaborator permissions (AC-01/02).
