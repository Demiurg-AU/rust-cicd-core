#!/usr/bin/env bash
# release-source-check.sh <git-ref> <commit-sha> <approved-branch>
# Approved-source policy for releases (SLSA-D "build from unofficial ref"):
#   - the ref is a strict semver tag refs/tags/vX.Y.Z (or refs/heads/main for a dry run; publish is tag-gated),
#   - a tag points exactly at the built commit,
#   - the built commit is reachable from the protected branch (so it passed required CI before release).
# Reproducibility proves WHAT was built; this check proves the source was AUTHORIZED.
set -euo pipefail
ref="${1:?ref}" sha="${2:?sha}" main="${3:?approved branch}"
case "$ref" in
  refs/heads/main) ;;
  refs/tags/*)
    [[ "$ref" =~ ^refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "RELEASE ref not approved: $ref"; exit 1; } ;;
  *) echo "RELEASE ref not approved: $ref"; exit 1 ;;
esac
git cat-file -e "$sha^{commit}" 2>/dev/null || { echo "RELEASE source commit unknown: $sha"; exit 1; }
if [[ "$ref" == refs/tags/* ]]; then
  t=$(git rev-parse -q --verify "$ref^{commit}") || { echo "RELEASE tag missing: $ref"; exit 1; }
  [ "$t" = "$(git rev-parse "$sha^{commit}")" ] || { echo "RELEASE tag does not point at built commit: $ref"; exit 1; }
fi
git rev-parse -q --verify "$main^{commit}" >/dev/null || { echo "RELEASE approved branch missing: $main"; exit 1; }
git merge-base --is-ancestor "$sha" "$main" || { echo "RELEASE source not approved: $sha is not on $main"; exit 1; }
# a release tag names the package version of the built commit: v0.3.1 shipped with Cargo.toml 0.3.0, and its SBOM said
# rust-cicd-core@0.3.0 (found 2026-11-30). [package] version, or [workspace.package] version when it is inherited.
if [[ "$ref" == refs/tags/* ]]; then
  want="${ref#refs/tags/v}"
  got="$(git show "$sha:Cargo.toml" 2>/dev/null | python3 -c '
import sys, tomllib
d = tomllib.loads(sys.stdin.read()); v = d.get("package", {}).get("version")
if isinstance(v, dict) and v.get("workspace"): v = d.get("workspace", {}).get("package", {}).get("version")
print(v if isinstance(v, str) else "")' 2>/dev/null || true)"
  [ "$got" = "$want" ] || { echo "RELEASE version mismatch: tag v$want, Cargo.toml version '${got:-<none>}' at $sha"; exit 1; }
fi
echo "RELEASE source approved: $ref $sha on $main"
