#!/usr/bin/env bash
# Toolchain watch (E-10 follow-up; advisory, NOT a gate: it runs on a schedule only, never on a PR, and no ruleset
# requires it). Early signal for the next pin move, before a compiler regression reaches the pin:
#   1. every upstream reproducer kept in docs/experiments/evidence/*/repro-*.rs must compile on each toolchain
#      (they are fixed regressions; a FAIL means one came back)
#   2. the crate builds and its tests pass on each toolchain (same commit, same Cargo.lock, --locked --offline)
#   3. NEW-STABLE when the stable channel is newer than the pin (rust-toolchain.toml): time to run the E-10 checklist
#   toolchain-watch.sh <repo-dir> <out-dir> [toolchain...]    (default toolchains: stable beta)
# Exit: 0 all PASS (NEW-STABLE is a notice, not a failure), 1 a case failed, 2 usage/setup error.
# Every code-executing cargo call runs jailed (sandbox.sh, threat CI-9); rustc on a reproducer only compiles a
# library (no build script, no proc macro, nothing executes).
set -uo pipefail
die() { echo "WATCH $*"; exit 2; }
[ $# -ge 2 ] || die "usage: toolchain-watch.sh <repo-dir> <out-dir> [toolchain...]"
ROOT="$(cd "$1" && pwd)" || die "no repo dir $1"; OUT="$2"; shift 2
TCS=("$@"); [ ${#TCS[@]} -gt 0 ] || TCS=(stable beta)
SANDBOX_SH="$(dirname "${BASH_SOURCE[0]}")/sandbox.sh"
[ -f "$SANDBOX_SH" ] || die "missing $SANDBOX_SH (no unjailed mode)"
# shellcheck source=sandbox.sh
. "$SANDBOX_SH"
sandbox_enable
mkdir -p "$OUT" || die "cannot create $OUT"; OUT="$(cd "$OUT" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/toolchain-watch.XXXXXX")"; export SANDBOX_WORK="$WORK"
printf 'case\ttoolchain\trustc\tverdict\texit\n' > "$OUT/results.tsv"

PIN="$(sed -n 's/^channel = "\([0-9]*\.[0-9]*\.[0-9]*\)"$/\1/p' "$ROOT/rust-toolchain.toml")"
[ -n "$PIN" ] || die "rust-toolchain.toml has no exact x.y.z channel"
echo "WATCH pin $PIN"

# dependencies once, outside the jail (network), from an empty directory with an explicit manifest (as ci-local)
( cd "$WORK" && RUSTUP_TOOLCHAIN="$PIN" command cargo fetch --locked --manifest-path "$ROOT/Cargo.toml" ) \
  > "$OUT/fetch.log" 2>&1 || die "cargo fetch failed (see fetch.log)"

fails=0
record() { # <case> <toolchain> <rustc> <exit> <log>
  local v=PASS; [ "$4" -eq 0 ] || { v=FAIL; fails=$((fails + 1)); }
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$v" "$4" >> "$OUT/results.tsv"
  echo "WATCH [$v] $1 on $2 ($3)"
  [ "$v" = PASS ] || { echo "--- $5 (tail)"; tail -20 "$5"; }
}

for t in "${TCS[@]}"; do
  case "$t" in stable|beta|[0-9]*.[0-9]*.[0-9]*|nightly-[0-9]*-[0-9]*-[0-9]*) ;; *) die "toolchain name not allowed: $t";; esac
  rv="$(RUSTUP_TOOLCHAIN="$t" rustc --version 2>/dev/null)" || die "toolchain $t not installed"
  rshort="$(awk '{print $2, $3}' <<< "$rv" | tr -d '(')"
  n=0
  for f in "$ROOT"/docs/experiments/evidence/*/repro-*.rs; do
    [ -f "$f" ] || continue; n=$((n + 1))
    id="repro:$(basename "$(dirname "$f")")/$(basename "$f" .rs)"; log="$OUT/${id//[:\/]/_}.$t.log"; mkdir -p "$WORK/repro-$t"
    RUSTUP_TOOLCHAIN="$t" rustc --edition 2021 --crate-type lib --out-dir "$WORK/repro-$t" "$f" > "$log" 2>&1
    record "$id" "$t" "$rshort" $? "$log"
  done
  [ "$n" -gt 0 ] || die "no reproducer found under docs/experiments/evidence/*/repro-*.rs"
  for c in build test; do
    log="$OUT/crate-$c.$t.log"
    ( cd "$ROOT" && RUSTUP_TOOLCHAIN="$t" CARGO_TARGET_DIR="$WORK/target-$t" cargo "$c" --locked --offline --all-targets ) \
      > "$log" 2>&1
    record "crate:$c" "$t" "$rshort" $? "$log"
  done
done

stable="$(RUSTUP_TOOLCHAIN=stable rustc --version 2>/dev/null | awk '{print $2}')"
if [ -n "$stable" ] && [ "$stable" != "$PIN" ] && [ "$(printf '%s\n%s\n' "$PIN" "$stable" | sort -V | tail -1)" = "$stable" ]; then
  echo "WATCH NEW-STABLE $stable (pin $PIN): run the E-10 checklist (docs/experiments/rust-1.100.1-compat.md)"
  echo "NEW-STABLE	$stable	pin	$PIN" > "$OUT/new-stable.txt"
fi
rm -rf "$WORK"
echo "WATCH failed=$fails"
[ "$fails" -eq 0 ]
