#!/usr/bin/env bash
# E-11 runs: for every kept variant (variants/<id>.patch), the baseline and the template stage 3a, as the clean
# Quick Start user. Resumable: a variant with a line in results.tsv is skipped.
#   runs.sh <e10 dir> <rust-cicd-core checkout (template)> [control-runs=3]
set -uo pipefail
E="$(cd "${1:?e10 dir}" && pwd)"; T="$(cd "${2:?template checkout}" && pwd)"; NCTL="${3:-3}"
export PATH="$HOME/.cargo/bin:$HOME/.elan/bin:$PATH"
R="$E/results.tsv"; [ -f "$R" ] || printf 'id\tbase_exit\tbase_first\tbase_secs\ttpl_exit\ttpl_not_pass\ttpl_secs\n' > "$R"
crate="$E/crate"
if [ ! -d "$crate/.git" ]; then
  git clone -q "$E/orig" "$crate" && git -C "$crate" checkout -q -b e10 76af4738e7ddbab884b68c46ee82a0810adc3506
fi
git -C "$crate" config user.name e10; git -C "$crate" config user.email e10@local

baseline() { # <worktree> -> first failing step or "-"
  local w="$1"; cp "$T/pilots/humantime/overlay/Cargo.lock" "$w/Cargo.lock"
  ( cd "$w" && CARGO_TARGET_DIR="$E/target-base" cargo fmt --check > "$E/logs/$id.base-fmt.log" 2>&1 ) || { echo fmt; return 1; }
  ( cd "$w" && CARGO_TARGET_DIR="$E/target-base" cargo clippy --offline --locked --all-targets -- -D warnings > "$E/logs/$id.base-clippy.log" 2>&1 ) || { echo clippy; return 1; }
  ( cd "$w" && CARGO_TARGET_DIR="$E/target-base" cargo test --offline --locked --all-targets > "$E/logs/$id.base-test.log" 2>&1 ) || { echo test; return 1; }
  echo -
}

one() { # <id> <commit>
  local id="$1" sha="$2" w="$E/wt/$1" s first be te np
  git -C "$crate" worktree add -q --detach "$w" "$sha"
  s=$(date +%s); first="$(baseline "$w")"; be=$?; local bs=$(( $(date +%s) - s ))
  git -C "$crate" worktree remove --force "$w"
  # template: the humantime pilot with only CRATE_URL/CRATE_SHA changed (fresh work dir every run)
  local p="$T/pilots/e10-$id"; mkdir -p "$p"
  cp -r "$T/pilots/humantime/overlay" "$T/pilots/humantime/claims.tsv" "$T/pilots/humantime/claims-3b.tsv" "$p/"
  sed -e "s#^CRATE_URL=.*#CRATE_URL=$crate#" -e "s#^CRATE_SHA=.*#CRATE_SHA=$sha#" "$T/pilots/humantime/pilot.env" > "$p/pilot.env"
  s=$(date +%s); ( cd "$T" && EXT_OFFLINE=1 bash scripts/pilot.sh "pilots/e10-$id" 3a ) > "$E/logs/$id.tpl.log" 2>&1; te=$?
  local ts=$(( $(date +%s) - s ))
  np="$(grep -E '^    NOT PASS ' "$E/logs/$id.tpl.log" | sed -E 's/^    NOT PASS ([A-Za-z0-9]+) .*/\1/' | paste -sd, -)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$be" "$first" "$bs" "$te" "${np:--}" "$ts" >> "$R"
  echo "$id base=$be($first) tpl=$te(${np:--})"
}

mkdir -p "$E/logs" "$E/wt"
# controls: the unmodified crate must PASS both
for i in $(seq 1 "$NCTL"); do
  grep -q "^CTL$i	" "$R" || one "CTL$i" 76af4738e7ddbab884b68c46ee82a0810adc3506
done
for f in "$E"/variants/G*.patch; do
  id="$(basename "$f" .patch)"
  grep -q "^$id	" "$R" && continue
  git -C "$crate" checkout -q --detach 76af4738e7ddbab884b68c46ee82a0810adc3506
  git -C "$crate" apply "$f" && git -C "$crate" commit -q -am "$id" || { echo "$id apply failed"; continue; }
  git -C "$crate" tag -f "e10-$id" > /dev/null   # pilot.sh clones, then checks out the SHA: it must be reachable
  one "$id" "$(git -C "$crate" rev-parse HEAD)"
done
echo E10_DONE
