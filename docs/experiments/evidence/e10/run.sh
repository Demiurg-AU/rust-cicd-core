#!/usr/bin/env bash
# RCC-RUST-11001-COMPAT: Rust 1.100.0 vs 1.100.1 on one commit SHA and one Cargo.lock.
# Toolchain chosen per call by RUSTUP_TOOLCHAIN (as scripts/ci-local.sh does); the default toolchain and the
# repository pin (rust-toolchain.toml = 1.100.0) are not changed. No fuzzing, no network (cargo --offline).
set -uo pipefail
W="$(cd "$(dirname "$0")" && pwd)"
OUT="$W/out"; rm -rf "$OUT"; mkdir -p "$OUT"
TCS=(1.100.0 1.100.1)
res() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >>"$OUT/results.tsv"; }
printf 'case\ttoolchain\tverdict\texit\n' >"$OUT/results.tsv"

{
  echo "date_utc $(date -u +%FT%TZ)"
  echo "default_toolchain $(rustup default)"
  for t in "${TCS[@]}"; do echo "rustc[$t] $(rustc +"$t" -vV | tr '\n' ' ')"; echo "cargo[$t] $(cargo +"$t" -V)"; done
  echo "rcc_head $(git -C "$W/src" rev-parse HEAD) $(git -C "$W/src" describe --tags --exact-match 2>/dev/null)"
  echo "rcc_dirty $(git -C "$W/src" status --porcelain | wc -l)"
  echo "rcc_lock $(sha256sum "$W/src/Cargo.lock")"
  echo "ht_head $(git -C "$W/humantime" rev-parse HEAD)"
  echo "ht_lock $(sha256sum "$W/humantime/Cargo.lock")"
  echo "repro $(sha256sum "$W/primary/repro-166229.rs")"
} >"$OUT/env.txt"

run() { # <case> <toolchain> <dir> <cmd...>
  local c=$1 t=$2 d=$3; shift 3
  local log="$OUT/$c.$t.log"
  (cd "$d" && echo "\$ RUSTUP_TOOLCHAIN=$t $*" && RUSTUP_TOOLCHAIN=$t CARGO_TARGET_DIR="$W/target-$t" "$@") >"$log" 2>&1
  local rc=$?
  res "$c" "$t" "$([ $rc -eq 0 ] && echo PASS || echo FAIL)" "$rc"
}

for t in "${TCS[@]}"; do
  rm -rf "$W/target-$t"; mkdir -p "$W/target-$t/repro"
  # R1: the official minimal reproducer of rust-lang/rust#166229, built exactly as the issue says
  run R1-repro "$t" "$W/primary" rustc --edition 2021 --crate-type lib --out-dir "$W/target-$t/repro" repro-166229.rs
  # C1-C3: rust-cicd-core v0.3.1, its own suite
  run C1-rcc-build  "$t" "$W/src" cargo build  --locked --offline --all-targets
  run C2-rcc-test   "$t" "$W/src" cargo test   --locked --offline
  run C3-rcc-clippy "$t" "$W/src" cargo clippy --locked --offline --all-targets -- -D warnings
  # H1-H2: humantime pilot crate 76af473 with the pilot's overlay Cargo.lock
  run H1-ht-test    "$t" "$W/humantime" cargo test   --locked --offline
  run H2-ht-clippy  "$t" "$W/humantime" cargo clippy --locked --offline --all-targets
done
echo "default_toolchain_after $(rustup default)" >>"$OUT/env.txt"
for f in "$W/src/Cargo.lock" "$W/humantime/Cargo.lock"; do echo "lock_after $(sha256sum "$f")" >>"$OUT/env.txt"; done
grep -h "^test result:" "$OUT"/C2-*.log "$OUT"/H1-*.log /dev/null | sort | uniq -c >"$OUT/test-results-summary.txt"
(cd "$OUT" && sha256sum ./* >SHA256SUMS)
column -t "$OUT/results.tsv"
