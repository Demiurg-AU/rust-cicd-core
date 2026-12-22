#!/usr/bin/env bash
# Minimal Rust CI core, steps S0-S2 + gate self-test (canaries).
# Every step writes a log; results.tsv is the witness table. NO_WITNESS -> NO_CLOSE.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# helper scripts live next to this file; resolve BEFORE any cd (a relative $0/BASH_SOURCE breaks afterwards)
SD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
# preflight: name every missing tool before any gate runs. Without it a missing ssh-keygen (openssh-client) ended a
# clean-user run on a minimal Ubuntu with "ci-local produced no results (exit 127)" (2026-11-27). Exit 3; canary C110.
preflight() {
  local miss=() c s
  for c in git:git python3:python3 bwrap:bubblewrap ssh-keygen:openssh-client cargo:rustup rustc:rustup; do
    command -v "${c%%:*}" >/dev/null 2>&1 || miss+=("${c%%:*} (package ${c#*:})")
  done
  if command -v cargo >/dev/null 2>&1; then
    for s in nextest llvm-cov deny audit mutants vet semver-checks; do
      cargo "$s" --version >/dev/null 2>&1 || miss+=("cargo-$s (cargo install --locked, version in docs/QUICKSTART.md)")
    done
  fi
  if [ "${REQUIRE_LEAN:-1}" != 0 ]; then
    command -v elan >/dev/null 2>&1 || miss+=("elan (Lean, or REQUIRE_LEAN=0 for a crate without a Lean project)")
  fi
  if [ "${#miss[@]}" -gt 0 ]; then
    local out="" m; for m in "${miss[@]}"; do out+="${out:+; }$m"; done
    echo "PREFLIGHT missing: $out"
    echo "PREFLIGHT install them first: docs/QUICKSTART.md, step 1"
    return 3
  fi
  echo "PREFLIGHT ok"
}
# one run per user at a time: the socket canaries (C31, C97, C107, C108, C109, C112) open decoy sockets outside /tmp, and a
# concurrent run's decoy is a socket the jail can reach - two runs side by side failed C108 on a good crate (2026-11-27)
# The lock is held by flock(1) itself (-o: the script and its children never get the descriptor, so a stray child
# cannot keep it after the run). RCC_LOCKED marks the re-executed script.
if [ -z "${RCC_LOCKED:-}" ] && command -v flock >/dev/null; then
  RCC_LOCK="${RCC_LOCK:-${XDG_RUNTIME_DIR:-$HOME/.cache}/rust-cicd-core.lock}"; mkdir -p "$(dirname "$RCC_LOCK")"
  flock -n "$RCC_LOCK" true || echo "LOCK another rust-cicd-core run holds $RCC_LOCK; waiting"
  RCC_LOCKED=1 exec flock -o "$RCC_LOCK" bash "$SD/$(basename "$0")" "$@"
fi
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
EV="$ROOT/evidence/$STAMP"
mkdir -p "$ROOT/evidence"
# CI uploads exactly THIS run's directory (the repo also tracks older evidence dirs)
if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "evidence-dir=$EV" >> "$GITHUB_OUTPUT"; fi
mkdir "$EV" || { echo "witness directory unavailable: $EV" >&2; exit 1; }
RES="$EV/results.tsv"
printf 'id\tstep\texpect\texit\treason_check\tverdict\n' > "$RES"
: > "$EV/signatures.tsv"
export CARGO_TERM_COLOR=never
# Build outputs live OUTSIDE the repo/evidence folder: evidence holds only logs,
# and the run does not depend on being allowed to delete files in the project folder.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rust-cicd-core.XXXXXX")"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$WORK/target}"
# Code under test (build.rs, proc macros, tests, Lean elaboration) runs jailed: it cannot write the
# evidence, the scripts, .git, cargo config or the runner's command files (threat CI-9, gates S0s/C28/C29).
# shellcheck source=sandbox.sh
. "$SD/sandbox.sh"; export SANDBOX_WORK="$WORK"; sandbox_enable
# HOST: trusted scratch under WORK that is never a jail work dir. Files the host writes or must not have
# swapped (audit scripts, audit output) live here, not in a directory jailed code could write.
HOST="$WORK/host"; mkdir "$HOST"
export PY="${PY:-python3}"   # used by S1f/S1g before the Lean stage too

# --- toolchain selection BEFORE any rustc/cargo call (#45 item 8) ---
# rustup picks the toolchain from rust-toolchain(.toml) in the cwd and its parents: a checkout file with
# `path = "/abs/dir"` (or a legacy rust-toolchain file naming a directory) makes the first UNJAILED rustc/cargo
# call run a checkout-supplied binary - and it can print the pinned version. RUSTUP_TOOLCHAIN beats every
# such file, so it is set here from the validated pin (CI sets it in the workflow; S0b checks the two agree).
toolchain_check() { # <root> [channel]: every toolchain file under <root> (and the pin's parents) is plain;
  # with "channel" print the pin's exact version (the first rust-toolchain.toml from <root> upwards)
  "$PY" - "$1" "${2:-}" <<'PY'
import os, re, sys
root, want = os.path.realpath(sys.argv[1]), sys.argv[2]
try:
    import tomllib
except ImportError:
    sys.exit("RUST cannot validate toolchain files: python without tomllib (3.11+)")
files, pin, bad = [], None, []
for d, dirs, names in os.walk(root):
    dirs[:] = [x for x in dirs if x not in (".git", "target", "evidence", ".lake")]
    files += [os.path.join(d, n) for n in names if n in ("rust-toolchain", "rust-toolchain.toml")]
d = root
while True:
    for n in ("rust-toolchain", "rust-toolchain.toml"):
        f = os.path.join(d, n)
        if os.path.isfile(f) and f not in files: files.append(f)
    if pin is None and os.path.isfile(os.path.join(d, "rust-toolchain.toml")): pin = os.path.join(d, "rust-toolchain.toml")
    if d == "/": break
    d = os.path.dirname(d)
for f in sorted(files):
    if os.path.basename(f) == "rust-toolchain":
        bad.append(f"RUST legacy toolchain file not allowed (it can name a directory): {f}"); continue
    try:
        t = tomllib.load(open(f, "rb"))
    except Exception as e:
        bad.append(f"RUST toolchain file {f}: unreadable ({e})"); continue
    extra = set(t) - {"toolchain"}
    keys = set(t.get("toolchain", {})) - {"channel", "components", "profile", "targets"}
    for k in sorted(extra | keys):
        bad.append(f"RUST toolchain file {f}: forbidden key {k}")
if bad: sys.exit("\n".join(bad))
if want == "channel":
    if pin is None: sys.exit(f"RUST toolchain not pinned: no rust-toolchain.toml from {root} upwards")
    c = tomllib.load(open(pin, "rb")).get("toolchain", {}).get("channel", "")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", str(c)): sys.exit(f"RUST toolchain pin must be an exact x.y.z version: {pin}")
    print(c)
else:
    print(f"RUST toolchain files plain ({len(files)})")
PY
}
if [ -z "${RUSTUP_TOOLCHAIN:-}" ]; then
  # an invalid pin selects no toolchain at all (every rust call fails, S0b names the reason) - never the file's
  RUSTUP_TOOLCHAIN="$(toolchain_check "$ROOT" channel 2>/dev/null)" || RUSTUP_TOOLCHAIN=invalid-rust-pin
fi
export RUSTUP_TOOLCHAIN

# Validate and select the trusted Rust toolchain before preflight probes Cargo.  A checkout-controlled
# rust-toolchain.toml must never get to choose the first Cargo executable we run.
# flock re-execs the script above, before this point. Probe installed tools once in
# the active run, from the empty directory so Cargo reads no checkout configuration.
# The gate wrappers add project-specific arguments to cargo-deny/audit.
( cd "$SANDBOX_NEUTRAL" && unset -f cargo elan && preflight ) || exit 3

# --- environment witness ---
# No "| head" here: under pipefail a closed pipe (SIGPIPE) would abort the whole run before any gate (found 2026-11-17).
{
  echo "utc=$STAMP"; uname -a
  for t in cargo rustc cargo-clippy rustfmt cargo-nextest cargo-llvm-cov cargo-deny cargo-audit cargo-mutants cargo-vet; do
    p="$(command -v "$t" || true)"
    if [ -z "$p" ]; then echo "$t: MISSING"; continue; fi
    # rustup installs identical proxy shims; hash the real toolchain binary instead
    real="$p"; command -v rustup >/dev/null && real="$(rustup which "$t" 2>/dev/null || echo "$p")"
    case "$t" in cargo-*) ver="$(cargo "${t#cargo-}" --version 2>&1 | sed -n 1p)";; *) ver="$("$t" --version 2>&1 | sed -n 1p)";; esac
    echo "$t: $ver | sha256=$(sha256sum "$real" | cut -c1-64)"
  done
  echo "git_head=$(git rev-parse HEAD 2>/dev/null || echo none)"
  echo "cargo_lock_sha256=$(sha256sum Cargo.lock 2>/dev/null | cut -c1-64)"
} > "$EV/env.txt" 2>&1

# run <id> <name> <expect:pass|fail> <reason-regex-or-dash> <workdir> <cmd...>
# Check signature of a step (#45 item 4): its command with run-specific paths (under ROOT/WORK/EV), bare numbers and
# --locked normalised, one short hash per word. A canary named as the breaker of an assumption must start with the
# signature of its guard gate - it exercises the same check, not just any check (claim-verdict.sh).
# Run-specific values a check is invoked with but that do not select what it checks (a scratch repo's fresh commit ids,
# a fresh probe dir): registered by the code that creates them, mapped to a fixed token. Nothing else is normalized
# by pattern, so a meaningful argument - another file, another revision - still changes the signature (E3, C77).
declare -A SIG_VOLATILE=()
sig_volatile() { SIG_VOLATILE["$2"]="$1"; }   # <token> <value>
sig_of() {
  local a out=() r v
  for a in "$@"; do
    [ "$a" = --locked ] && continue
    for v in "${!SIG_VOLATILE[@]}"; do a="${a//"$v"/${SIG_VOLATILE[$v]}}"; done
    # the crate tree a check runs ON (the checkout, or a canary's copy of it under the work dir) is its operand, not
    # what the check is: one token, so a canary's signature starts with its guard's (Assumption Breaker Gate, #45
    # item 4). Files and anything else keep their names.
    if [ -d "$a" ] && { [ "$a" = "${ROOT:-}" ] || [[ -n "${WORK:-}" && "$a" == "$WORK"/* ]]; }; then a="<tree>"; fi
    # where this run lives (evidence dir, work dir, checkout): the same places under other names on another machine
    [ -n "${EV:-}" ] && a="${a//"$EV"/<ev>}"; [ -n "${WORK:-}" ] && a="${a//"$WORK"/<work>}"; [ -n "${ROOT:-}" ] && a="${a//"$ROOT"/<root>}"
    # machine-specific spellings of the same thing (Codex P2 on #55): the Lean toolchain name (CI links lean-X, a
    # local elan uses the channel; L0b checks the version either way), the cargo home and the home directory
    [ -n "${LTC_RUN:-}" ] && a="${a//"$LTC_RUN"/<lean-toolchain>}"
    [ -n "${LTC:-}" ] && a="${a//"$LTC"/<lean-toolchain>}"
    a="${a//"${CARGO_HOME:-$HOME/.cargo}"/<cargo-home>}"; a="${a//"$HOME"/<home>}"
    # a path inside the run's evidence or work dir names data the check reads (a theorem list, a canary copy's
    # file), not the check: one token, as before. Paths in the checkout (the template's scripts, config) keep their
    # names, so a check on another file of the checkout is another check (C77).
    a="$(sed -E "s#<(ev|work)>[^[:space:]'\";)]*#<data>#g" <<< "$a")"
    # a bare number is a parameter of the check (a coverage threshold), as in the breaker pairs C8@S1c
    [[ "$a" =~ ^[0-9]+$ ]] && a="<n>"
    out+=("$(printf '%s' "$a" | sha256sum | cut -c1-12)")
  done
  printf '%s' "${out[*]}"
}
run() {
  local id="$1" name="$2" expect="$3" rx="$4" wd="$5"; shift 5
  printf '%s\t%s\n' "$id" "$(sig_of "$@")" >> "$EV/signatures.tsv"
  local log="$EV/$id-$name.log" output="$WORK/$id.output" code
  if [ -z "${JAIL_MOCK:-}" ] && declare -F jail_armed >/dev/null && ! jail_armed; then
    echo "JAIL disarmed before $id: cargo/elan are not the sandbox wrappers" > "$output"; code=126
  elif ( cd "$wd" && "$@" ) > "$output" 2>&1; then code=0; else code=$?; fi
  { printf '$'; printf ' %q' "$@"; printf '\n'; cat "$output"; } > "$log"
  local rc="n/a" verdict
  if [ "$expect" = pass ]; then
    [ $code -eq 0 ] && verdict=PASS || verdict=FAIL
  else
    if [ $code -ne 0 ] && grep -Eq "$rx" "$output"; then rc=matched; verdict=PASS
    elif [ $code -ne 0 ]; then rc=unmatched; verdict=FAIL_WRONG_REASON
    else verdict=FAIL_GATE_DID_NOT_FIRE; fi
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$name" "$expect" "$code" "$rc" "$verdict" >> "$RES"
  echo "[$verdict] $id $name (exit $code)"
}

lean_project() {
  local files
  files="$(find "$1" -type d \( -name .lake -o -name .git -o -name evidence -o -name target -o -path "$1/fixtures" \) -prune -o -type f -name lakefile.toml -print)" ||
    { echo "LEAN project discovery failed"; return 1; }
  [ -n "$files" ] || { echo "LEAN project missing"; return 1; }
  [[ "$files" != *$'\n'* ]] || { echo "LEAN multiple projects: $files"; return 1; }
  printf '%s\n' "$files"
}
# Python for the Lean config parser (tomllib) must be >= PY_MIN (default 3.11); checked by L00.
py_check() {
  local py="${PY:-python3}" min="${PY_MIN:-3.11}"
  command -v "$py" >/dev/null || { echo "PYTHON missing: $py"; return 1; }
  "$py" - "$min" <<'PY'
import sys
want = tuple(int(x) for x in sys.argv[1].split("."))
have = sys.version_info[:len(want)]
if have < want:
    print(f"PYTHON too old: {sys.version.split()[0]} < {sys.argv[1]} (tomllib needed)"); sys.exit(1)
import tomllib  # noqa: F401
print(f"python ok: {sys.version.split()[0]}")
PY
}
# lean_mode: prints "run" or "skip". Skipping is allowed ONLY when no Lean project exists AND REQUIRE_LEAN=0.
lean_mode() {
  local out
  case "${REQUIRE_LEAN:-1}" in 0|1) ;; *) echo "REQUIRE_LEAN must be 0 or 1, got: ${REQUIRE_LEAN}"; return 1;; esac
  if out="$(lean_project "$1")"; then echo run; return 0; fi
  if [ "$out" = "LEAN project missing" ] && [ "${REQUIRE_LEAN:-1}" = 0 ]; then echo skip; return 0; fi
  echo "$out"; return 1
}
lean_text() {
  local files file code count=0
  files="$(find "$1" -type d -name .lake -prune -o -type f -name '*.lean' -print)" ||
    { echo "LEAN source discovery failed"; return 1; }
  [ -n "$files" ] || { echo "LEAN sources missing"; return 1; }
  while IFS= read -r file; do
    count=$((count + 1))
    if grep -nE '\b(sorry|admit)\b' "$file"; then
      echo "LEAN forbidden proof text: $file"; return 1
    else
      code=$?
      [ "$code" -eq 1 ] || { echo "LEAN source scan failed: $file"; return 1; }
    fi
  done <<< "$files"
  [ "$count" -gt 0 ]
}
lean_modules() {
  "$PY" - "$@" <<'PY'
import os
from pathlib import Path
import re
import sys
import tomllib

def walk_error(error):
    raise error

try:
    project = Path(sys.argv[1]).resolve()
    with (project / "lakefile.toml").open("rb") as f:
        config = tomllib.load(f)
    libraries = config.get("lean_lib", [])
    if not libraries:
        raise ValueError("no lean_lib in lakefile.toml")
    modules = set()
    module_sources = {}
    for lib in libraries:
        source = (project / config.get("srcDir", ".") / lib.get("srcDir", ".")).resolve()
        source.relative_to(project)
        if not source.is_dir():
            raise ValueError(f"source directory missing: {source}")
        roots = lib.get("roots", [lib["name"]])
        globs = lib.get("globs", roots)
        if not roots or not globs:
            raise ValueError(f"empty library roots/globs: {lib['name']}")
        def in_library(module):
            return any(module == r or module.startswith(r + ".") for r in roots) or any(
                (module == g[:-2] or module.startswith(g[:-1])) if g.endswith(".*")
                else module.startswith(g[:-1]) if g.endswith(".+")
                else module == g for g in globs
            )
        found = set()
        # Include unimported submodules as well as custom roots and globs.
        for directory, dirs, files in os.walk(source, onerror=walk_error):
            dirs[:] = sorted(d for d in dirs if d not in {".lake", ".git"})
            if any((Path(directory) / d).is_symlink() for d in dirs):
                raise ValueError(f"symlinked source directory: {directory}")
            for filename in sorted(files):
                if not filename.endswith(".lean") or filename == "lakefile.lean":
                    continue
                module = ".".join((Path(directory) / filename).relative_to(source).with_suffix("").parts)
                if not in_library(module):
                    continue
                if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_']*(\.[A-Za-z_][A-Za-z0-9_']*)*", module):
                    raise ValueError(f"unsupported module name: {module}")
                path = (Path(directory) / filename).resolve()
                if module in module_sources and module_sources[module] != path:
                    raise ValueError(f"ambiguous module source: {module}")
                module_sources[module] = path
                found.add(module)
        if not found:
            raise ValueError(f"no Lean source modules for library: {lib['name']}")
        modules.update(found)
    if len(sys.argv) > 2 and sys.argv[2] == "paths":
        print("\n".join(f"{m}\t{module_sources[m].relative_to(project)}" for m in sorted(modules)))
    else:
        print("\n".join(sorted(modules)))
except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
    sys.exit(f"AUDIT module discovery failed: {error}")
PY
}
lean_build() {
  local d="$1" mods m
  mods="$(lean_modules "$d")" || return 2
  [ -n "$mods" ] || { echo "AUDIT no build modules"; return 2; }
  local targets=()
  for m in $mods; do targets+=("+$m"); done
  ( cd "$d" && "${LX[@]}" lake build "${targets[@]}" )
}
lean_version() {
  local version
  version="$("${LX[@]}" lean --version 2>&1)" ||
    { echo "LEAN version command failed: $version"; return 1; }
  printf '%s\n' "$version"
  grep -Fq "version ${1##*:v}," <<< "$version" ||
    { echo "LEAN version does not match pin: $1"; return 1; }
}
pm_tests() {
  local line th t out count=0
  [[ -f "$1" && -r "$1" ]] || { echo 'proof-map missing/unreadable'; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" = \#* || ! "$line" =~ [^[:space:]] ]] && continue
    [[ "$line" = *$'\t'* ]] || { echo "proof-map malformed row: $line"; return 1; }
    th="${line%%$'\t'*}"; t="${line#*$'\t'}"
    [[ "$th" =~ [^[:space:]] && "$t" =~ [^[:space:]] && "$t" != *$'\t'* ]] ||
      { echo "proof-map malformed row: $line"; return 1; }
    count=$((count + 1))
    if ! out=$(cargo test --locked --lib -- --exact "$t" 2>&1); then
      echo "rust test missing/failed: $t"; printf '%s\n' "$out"; return 1
    fi
    # exactly one summary, and it is the one for one passed test (K2: a forged summary line printed next to the real
    # "0 passed" one, or before it, is not the result of the test)
    [ "$(grep -c '^test result:' <<< "$out")" -eq 1 ] && grep -Eq '^test result: ok\. 1 passed; 0 failed;' <<< "$out" &&
      grep -Eq '^running 1 test$' <<< "$out" ||
      { echo "rust test missing/failed: $t"; printf '%s\n' "$out"; return 1; }
    echo "ok $th -> $t"
  done < "$1"
  [ "$count" -gt 0 ] || { echo "proof-map has no test rows"; return 1; }
}
witness_check() {
  local res="$1"; shift
  awk -F'\t' -v expected="$*" '
    BEGIN {n=split(expected, ids, " "); for (i=1;i<=n;i++) want[ids[i]]=1}
    NR==1 {if ($0 != "id\tstep\texpect\texit\treason_check\tverdict") bad=1; next}
    {seen[$1]++; if (NF!=6 || $6!="PASS") bad=1; rows++}
    END {
      for (i=1;i<=n;i++) if (seen[ids[i]]!=1) {print "witness missing gate: " ids[i]; bad=1}
      if (!rows) {print "witness has no gate rows"; bad=1}
      for (id in seen) { if (seen[id]!=1) bad=1; if (!(id in want)) {print "witness unlisted gate: " id; bad=1} }
      exit bad
    }' "$res"
}
seal_evidence() {
  local dir="$1"; shift
  rm -f "$dir/SHA256SUMS" ||
    { echo "witness checksum failed"; return 1; }
  printf '%s\n' "$@" > "$dir/expected-gates.txt" ||
    { echo "witness gate inventory failed"; return 1; }
  witness_check "$dir/results.tsv" "$@" || return 1
  ( cd "$dir" && sha256sum ./*.log env.txt expected-gates.txt results.tsv signatures.tsv summary.txt lean-theorems.txt report.json report.sarif > SHA256SUMS ) ||
    { echo "witness checksum failed"; return 1; }
}

# --- S0b: the Rust toolchain is pinned in-repo and the running rustc matches it ---
rust_pin() { # <rust-toolchain.toml> <rustc --version output>
  local f="$1" have="$2" want
  [ -f "$f" ] || { echo "RUST toolchain not pinned: $f missing"; return 1; }
  want="$(sed -n 's/^channel *= *"\([0-9][0-9.]*\)".*/\1/p' "$f")"
  [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "RUST toolchain pin must be an exact x.y.z version: $f"; return 1; }
  [[ "$have" == "rustc $want "* ]] || { echo "RUST toolchain mismatch: pinned $want, running ${have:-none}"; return 1; }
  echo "rust ok: $want"
}
rust_pin_strict() { toolchain_check "$ROOT" && rust_pin "$@"; }   # S0b: plain toolchain files AND the pin runs
RUSTC_VERSION="$(rustc --version 2>&1 || true)"
# rustup resolves rust-toolchain.toml from the project dir upwards; do the same (fixtures inherit the root pin)
PIN_DIR="$ROOT"; while [ "$PIN_DIR" != / ] && [ ! -f "$PIN_DIR/rust-toolchain.toml" ]; do PIN_DIR="$(dirname "$PIN_DIR")"; done
echo "rust_pin_file=$PIN_DIR/rust-toolchain.toml | RUSTUP_TOOLCHAIN=$RUSTUP_TOOLCHAIN | $RUSTC_VERSION" >> "$EV/env.txt"
run S0b rust-toolchain-pinned pass - "$ROOT" rust_pin_strict "${PIN_DIR%/}/rust-toolchain.toml" "$RUSTC_VERSION"
# S0s: the jail must actually start (no bubblewrap / no user namespaces -> every jailed gate would fail anyway)
run S0s sandbox-active pass - "$ROOT" sandbox bash -c 'echo "SANDBOX active"'
# S0f: dependencies are downloaded BEFORE any jailed step (the jail has no network); fetch runs no project code
run S0f fetch-dependencies pass - "$ROOT" cargo fetch --locked
# --- S0: skeleton builds with the locked graph ---
run S0a build pass - "$ROOT" cargo build --locked --all-targets
# --- S1: quality ---
run S1a fmt pass - "$ROOT" cargo fmt --all -- --check
run S1b clippy pass - "$ROOT" cargo clippy --locked --all-targets -- -D warnings
# S1e: no panicking construct in non-test code (lib + bins; cargo's default targets exclude tests).
# A panic in shipped code is a denial of service; a local #[allow(...)] stays visible in review.
NOPANIC=(-F clippy::indexing_slicing -F clippy::string_slice -F clippy::arithmetic_side_effects
  -F clippy::unwrap_used -F clippy::expect_used -F clippy::panic -F clippy::unreachable
  -F clippy::todo -F clippy::unimplemented -F clippy::panic_in_result_fn)
run S1e no-panic-lints pass - "$ROOT" cargo clippy --locked -- -D warnings "${NOPANIC[@]}"
# S1f/S1g: judge the program that ships (threat CODE-2). Every other gate judges a variant: tests run in the
# dev profile with cfg(test) and the env cargo sets, clippy under cfg(clippy), Kani under cfg(kani), fuzzing under
# cfg(fuzzing). A fork on any of these lets the judged variant be correct and the shipped one wrong.
# S1f (behaviour): the test binaries, built in RELEASE, run directly under `env -i` (no CARGO_* runtime variables).
release_tests() { # <crate dir>
  local exes n=0 e
  # --all-targets: benches too (E-11 G187: a regression only a bench exercised passed S1f; `cargo test --all-targets`
  # caught it). A bench runs without arguments: `-q` is a name filter to a harness = false bench (0 benches run).
  exes="$(cd "$1" && cargo test --release --locked --all-targets --no-run --message-format=json 2>/dev/null | "$PY" -c '
import json, sys
for line in sys.stdin:
    try: m = json.loads(line)
    except ValueError: continue
    if m.get("reason") == "compiler-artifact" and (m.get("profile") or {}).get("test") and m.get("executable"):
        print((m.get("target") or {}).get("kind", ["?"])[0] + "\t" + m["executable"])')" || { echo "RELEASE-TESTS build failed"; return 1; }
  [ -n "$exes" ] || { echo "RELEASE-TESTS no test binary built"; return 1; }
  local kind args
  while IFS=$'\t' read -r kind e; do
    n=$((n + 1)); echo "RELEASE-TESTS run $kind $(basename "$e")"
    args=(-q); [ "$kind" = bench ] && args=()
    ( cd "$1" && sandbox env -i PATH=/usr/bin:/bin "$e" "${args[@]}" ) || { echo "RELEASE-TESTS FAILED: $(basename "$e") (release profile, clean environment)"; return 1; }
  done <<< "$exes"
  echo "RELEASE-TESTS $n binaries passed in release under env -i"
}
run S1f release-clean-env-tests pass - "$ROOT" release_tests "$ROOT"
# S1g (syntax): shipped source (src/ minus the spec files in spec-paths.txt) may not branch on a judging context.
# Allowed: `#[cfg(test)]` / `#[cfg(kani)]` directly on a `mod` item (the spec modules). Flagged: any other
# cfg/cfg!/cfg_attr naming test, debug_assertions, kani, fuzzing, clippy, miri, coverage, and string literals
# naming CARGO_* or RUST_TEST* variables (runtime "am I under cargo?" checks). Heuristic: macros or concat! can
# hide a fork from this scan; S1f is the behavioural check behind it.
judge_forks() { # <crate dir>
  # the files to scan are the files the SHIPPED build compiles (rustc dep-info of a release lib+bins build):
  # #[path = "../x.rs"] modules and include!() files outside src/ are in it; src/ is walked as well
  local t; t="$(mktemp -d "${SANDBOX_WORK:-${TMPDIR:-/tmp}}/s1g.XXXXXX")"
  ( cd "$1" && CARGO_TARGET_DIR="$t" cargo build --release --locked --lib --bins -q ) >/dev/null 2>&1 \
    || { echo "JUDGE-FORK shipped build failed (cannot list the compiled sources)"; return 1; }
  "$PY" - "$1" "$t" "${CARGO_HOME:-$HOME/.cargo}" <<'PY'
import os, re, sys
root = sys.argv[1]
def compiled_sources(target, crate_root, cargo_home):
    found = set()
    for d, _, names in os.walk(target):
        for nm in names:
            if not nm.endswith(".d"): continue
            try: text = open(os.path.join(d, nm)).read()
            except OSError: continue
            for line in text.splitlines():
                if ":" not in line: continue
                for p in line.split(":", 1)[1].replace("\\ ", "\0").split():
                    p = p.replace("\0", " ")
                    p = os.path.realpath(p if os.path.isabs(p) else os.path.join(crate_root, p))
                    # every compiled input, whatever its extension: include!("x.inc") and #[path = "x.txt"] are Rust too
                    if os.path.isfile(p) and not p.startswith(os.path.realpath(cargo_home) + os.sep):
                        found.add(p)
    return found
compiled = compiled_sources(sys.argv[2], root, sys.argv[3])
if not compiled: sys.exit("JUDGE-FORK no compiled source found in the shipped build's dep-info")
spec = set()
try:
    for line in open(os.path.join(root, "spec-paths.txt")):
        line = line.strip()
        if line and not line.startswith("#"): spec.add(os.path.normpath(line))
except OSError:
    pass
def is_spec(rel):
    return any(rel == p or rel.startswith(p + os.sep) for p in spec)
JUDGE = r"\b(test|debug_assertions|kani|fuzzing|clippy|miri|coverage)\b"
CFG = re.compile(r"(#!?\[\s*cfg(_attr)?\s*\(|\bcfg!\s*\()")
ALLOWED_ATTR = re.compile(r"^\s*#\[\s*cfg\s*\(\s*(test|kani)\s*\)\s*\]\s*$")
MOD = re.compile(r"^\s*(pub(\([^)]*\))?\s+)?mod\s+(?:r#)?\w+")
ENVLIT = re.compile(r'"(CARGO_[A-Z0-9_]*|RUST_TEST[A-Z0-9_]*)"')
def rust_blank(text):
    """Rust lexing just far enough to blank comments (nested /* */ too), string, byte, raw-string and char
    literals - newlines kept, delimiters kept - so cfg expressions are cut by real parentheses only.
    Char literal vs lifetime as rustc decides: ' + escape or ' + one char + ' is a char literal, else a lifetime.
    Returns (code, problem); an unterminated comment or literal is a problem (fail closed)."""
    out, k, n = [], 0, len(text)
    blank = lambda seg: "".join(ch if ch == "\n" else " " for ch in seg)
    while k < n:
        c = text[k]
        if text.startswith("//", k):
            e = text.find("\n", k); e = n if e < 0 else e
            out.append(blank(text[k:e])); k = e; continue
        if text.startswith("/*", k):
            depth, e = 1, k + 2
            while e < n and depth:
                if text.startswith("/*", e): depth += 1; e += 2
                elif text.startswith("*/", e): depth -= 1; e += 2
                else: e += 1
            if depth: return None, f"unterminated block comment at offset {k}"
            out.append(blank(text[k:e])); k = e; continue
        m = re.match(r'(b|c)?r(#*)"', text[k:]) if c in "brc" and (k == 0 or not (text[k - 1].isalnum() or text[k - 1] == "_")) else None
        if m:
            close = '"' + m.group(2); e = text.find(close, k + m.end())
            if e < 0: return None, f"unterminated raw string at offset {k}"
            e += len(close); out.append(text[k] + blank(text[k + 1:e - 1]) + text[e - 1]); k = e; continue
        if c == '"' or (c in "bc" and text.startswith('"', k + 1) and (k == 0 or not (text[k - 1].isalnum() or text[k - 1] == "_"))):
            s0 = k if c == '"' else k + 1; e = s0 + 1
            while e < n and text[e] != '"': e += 2 if text[e] == "\\" else 1
            if e >= n: return None, f"unterminated string at offset {k}"
            out.append(text[k:s0 + 1] + blank(text[s0 + 1:e]) + '"'); k = e + 1; continue
        if c == "'":
            if text.startswith("\\", k + 1):
                e = k + 3   # the backslash AND the escaped char ('\\', '\'') are one unit
                while e < n and text[e] != "'": e += 2 if text[e] == "\\" else 1
                if e >= n: return None, f"unterminated char literal at offset {k}"
                out.append("'" + blank(text[k + 1:e]) + "'"); k = e + 1; continue
            if k + 2 < n and text[k + 2] == "'" and text[k + 1] != "\n":
                out.append("' '"); k += 3; continue
            out.append(c); k += 1; continue   # a lifetime
        out.append(c); k += 1
    return "".join(out), None
# cfg, cfg_attr, cfg! and the cfg_select!/cfg_match! macros, with ANY invocation delimiter: cfg!(..), cfg![..], cfg!{..}
START = re.compile(r"(#!?\[\s*)?\bcfg(_attr|_select|_match)?\s*(!\s*)?([\(\[\{])")
PAIR = {"(": ")", "[": "]", "{": "}"}
bad = []; files = 0
walked = {os.path.realpath(os.path.join(d, nm)) for d, _, names in os.walk(os.path.join(root, "src")) for nm in names if nm.endswith(".rs")}
for path in sorted(compiled | walked):
        name = os.path.basename(path); rel = os.path.relpath(path, os.path.realpath(root))
        if is_spec(rel): continue
        files += 1
        try: raw = open(path, encoding="utf-8").read()
        except UnicodeDecodeError:
            files -= 1; continue          # not UTF-8: rustc cannot compile it as source (include_bytes! data)
        lits = raw
        text, problem = rust_blank(raw)
        if problem:
            if path.endswith(".rs"): bad.append(f"{rel}: cannot read safely ({problem})"); continue
            # a non-.rs input that does not lex as Rust is data (include_str!: README, ...): scan its raw text for
            # cfg forks anyway (over-approximation), skip the literal check
            text, lits = raw, ""
        # whole cfg expressions, balanced parentheses, across lines (a multi-line #[cfg(any(test, kani))] too)
        for m in START.finditer(text):
            k, stack = m.end(), [PAIR[m.group(4)]]
            while k < len(text) and stack:
                ch = text[k]
                if ch in PAIR: stack.append(PAIR[ch])
                elif ch in ")]}":
                    if ch != stack.pop(): stack = []; k = len(text); break   # mismatched: take the rest (fail closed)
                k += 1
            expr = text[m.start():k]
            if not re.search(JUDGE, expr): continue
            line = text.count("\n", 0, m.start()) + 1
            first = raw.split("\n")[line - 1].strip()
            if m.group(1) and not m.group(2) and m.group(4) == "(" and re.fullmatch(r"cfg\s*\(\s*(test|kani)\s*\)", text[m.end(1) if m.group(1) else m.start():k].strip()):
                rest = text[k:].lstrip()
                if rest.startswith("]"):
                    after = rest[1:].lstrip()
                    while after.startswith("#["):
                        after = after[after.find("]") + 1:].lstrip()
                    if MOD.match(after): continue
            bad.append(f"{rel}:{line}: {first}")
        for i, l in enumerate(lits.split("\n")):
            if ENVLIT.search(l): bad.append(f"{rel}:{i + 1}: {raw.split(chr(10))[i].strip()}")
if files == 0: sys.exit("JUDGE-FORK no shipped source found under src/")
for b in bad: print("JUDGE-FORK " + b)
if bad: sys.exit(1)
print(f"JUDGE-FORK none in {files} shipped source files")
PY
}
run S1g no-judge-forks pass - "$ROOT" judge_forks "$ROOT"
# S1c in two steps so the log says WHY it failed (cargo-llvm-cov alone exits 1 without a reason).
coverage_gate() { # <min line %>
  # The profile is written by the process under test, so the measurement is only as good as what that process
  # cannot do (#45 item 7): S1i forbids unsafe code in every target (no direct write to the counter section),
  # the test binaries run jailed WITHOUT procfs (no /proc/self/mem), each binary gets its own profile path that
  # the runtime rewrites at exit (run-<pid>.profraw; in the jail's pid namespace the test binary is pid 2, child
  # processes such as the CLI binary under test get their own), any other file fails the gate, and a binary that
  # does not exit 0 fails the gate. Residual: a crafted run-<n>.profraw posing as a child's profile. Instrumentation, merge and report use the pinned toolchain's llvm-tools directly.
  local min="$1"
  (
    set -o pipefail
    ct="$CARGO_TARGET_DIR/coverage"; rm -rf "$ct"; mkdir -p "$ct/prof"
    # -F unsafe_code on the instrumented build itself: S1i (clippy) does not see code under #[cfg(not(clippy))]
    # (Codex P1 on #54, C68); cargo caps lints for registry dependencies, so only workspace code is held to it
    export CARGO_TARGET_DIR="$ct/target" RUSTFLAGS="${RUSTFLAGS:-} -C instrument-coverage --cfg=coverage -F unsafe_code"
    sysroot="$(rustc --print sysroot)" && host="$(rustc -vV | sed -n 's/^host: //p')" && tools="$sysroot/lib/rustlib/$host/bin" &&
      [ -x "$tools/llvm-profdata" ] && [ -x "$tools/llvm-cov" ] || { echo "COVERAGE llvm-tools missing (rustup component add llvm-tools)"; exit 1; }
    exes="$(cargo test --locked --no-run --message-format=json 2>/dev/null | "$PY" -c '
import json, sys
for line in sys.stdin:
    try: m = json.loads(line)
    except ValueError: continue
    if m.get("reason") == "compiler-message" and (m.get("message") or {}).get("level") == "error":
        print("COVERAGE build error: " + (m["message"].get("message") or ""), file=sys.stderr)
    if m.get("reason") == "compiler-artifact" and m.get("executable"):
        print(("T " if (m.get("profile") or {}).get("test") else "B ") + m["executable"])')" || { echo "COVERAGE build failed"; exit 1; }
    grep -q '^T ' <<< "$exes" || { echo "COVERAGE no test binary built"; exit 1; }
    n=0; objs=()
    while read -r k e; do objs+=(-object "$e"); done <<< "$exes"
    while read -r k e; do
      [ "$k" = T ] || continue
      n=$((n + 1)); pd="$ct/run/$n"; mkdir -p "$pd"
      ( SANDBOX_NOPROC=1 SANDBOX_RW="$pd" sandbox env -i PATH=/usr/bin:/bin LLVM_PROFILE_FILE="$pd/run-%p.profraw" "$e" -q ) ||
        { echo "COVERAGE tests failed: $(basename "$e")"; exit 1; }
      bad="$(find "$pd" -mindepth 1 ! -regex '.*/run-[0-9]+\.profraw' -printf '%f ')"
      [ -z "$bad" ] || { echo "COVERAGE profile tampered: $(basename "$e") left unexpected files: $bad"; exit 1; }
      [ -s "$pd/run-2.profraw" ] || { echo "COVERAGE profile tampered: $(basename "$e") wrote no profile of its own (run-2.profraw)"; exit 1; }
      for f in "$pd"/run-*.profraw; do mv "$f" "$ct/prof/$n-$(basename "$f")"; done
    done <<< "$exes"
    SANDBOX_RW="$ct" sandbox "$tools/llvm-profdata" merge -sparse "$ct"/prof/*.profraw -o "$ct/merged.profdata" || { echo "COVERAGE profile merge failed"; exit 1; }
    SANDBOX_RW="$ct" sandbox "$tools/llvm-cov" export -summary-only -instr-profile="$ct/merged.profdata" "${objs[@]}" \
      -ignore-filename-regex='(/\.cargo/(registry|git)/|/rustc/[0-9a-f]+/|/\.rustup/|(^|/)(tests|examples|benches)/|(^|/)tests\.rs$|/target/)' > "$ct/summary.json" ||
      { echo "COVERAGE report missing"; exit 1; }
    "$PY" - "$ct/summary.json" "$min" "$n" <<'PY'
import json, sys
t = json.load(open(sys.argv[1]))["data"][0]["totals"]["lines"]
print(f"TOTAL lines {t['covered']}/{t['count']} = {t['percent']:.2f}% ({sys.argv[3]} test binaries, run without procfs)")
sys.exit(0 if t["count"] and t["percent"] >= float(sys.argv[2]) else 3)
PY
    rc=$?; [ "$rc" -eq 0 ] || { [ "$rc" -eq 3 ] && echo "COVERAGE below threshold: lines < $min%" || echo "COVERAGE report unreadable"; exit 1; }
  )
}
# S1i: no unsafe code in any target (lib, bins, tests): a test could otherwise write the coverage counter section
# (__start___llvm_prf_cnts) directly and fake S1c (#45 item 7, C65)
run S1i no-unsafe-code pass - "$ROOT" cargo clippy --locked --all-targets -- -F unsafe_code
run S1c test-coverage pass - "$ROOT" coverage_gate 80
# S1d: mutation testing. Coverage says code RAN; mutants say tests CATCH changes.
# PASS only if no mutant is missed or timed out and at least one was caught (no vacuous pass).
# Exclusions: mutants-exclusions.tsv, "<regex>\t<justification>"; an empty justification is a FAIL.
# mutants run in parallel (E-8, docs/experiments/mutants-jobs.md): on humantime and R4, 4 vCPU, --jobs 2/3 gave the
# same per-mutant outcomes as --jobs 1 (except the already-unstable src/date.rs:311:16) in 39-54 % less wall time.
# Default: one job per CPU but one, within the measured 1..3; RCC_MUTANTS_JOBS overrides (a positive integer).
mutants_jobs() {
  local n="${RCC_MUTANTS_JOBS:-}"
  if [ -n "$n" ]; then
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || { echo "MUTANTS RCC_MUTANTS_JOBS must be a positive integer (got '$n')" >&2; return 1; }
    echo "$n"; return 0
  fi
  n=$(( $(nproc 2>/dev/null || echo 2) - 1 )); [ "$n" -ge 1 ] || n=1; [ "$n" -le 3 ] || n=3; echo "$n"
}
mutants_gate() {
  local d="$1" out="$2" re why rc jobs; shift 2
  local args=()
  jobs="$(mutants_jobs)" || return 1
  echo "MUTANTS jobs=$jobs"
  if [ -f "$d/mutants-exclusions.tsv" ]; then
    while IFS=$'\t' read -r re why || [ -n "$re" ]; do
      [[ -z "$re" || "$re" == \#* ]] && continue
      [[ "$why" =~ [^[:space:]] ]] || { echo "MUTANTS exclusion without justification: $re"; return 1; }
      args+=(--exclude-re "$re")
    done < "$d/mutants-exclusions.tsv"
  fi
  rm -rf "$out" 2>/dev/null; mkdir -p "$out"
  ( cd "$d" && unset CARGO_TARGET_DIR && SANDBOX_RW="$out" cargo mutants --test-tool nextest --no-shuffle --jobs "$jobs" -o "$out" "${args[@]}" "$@" ); rc=$?
  local o="$out/mutants.out"
  [ -f "$o/outcomes.json" ] || { echo "MUTANTS no outcomes (exit $rc)"; return 1; }
  if [ -s "$o/missed.txt" ]; then sed 's/^/MISSED /' "$o/missed.txt"; return 1; fi
  if [ -s "$o/timeout.txt" ]; then sed 's/^/TIMEOUT /' "$o/timeout.txt"; return 1; fi
  [ -s "$o/caught.txt" ] || { echo "MUTANTS none caught (vacuous)"; return 1; }
  [ "$rc" -eq 0 ] || { echo "MUTANTS cargo-mutants exit $rc"; return 1; }
  echo "MUTANTS caught=$(wc -l < "$o/caught.txt") unviable=$(grep -c . "$o/unviable.txt")"
}
run S1d mutation pass - "$ROOT" mutants_gate "$ROOT" "$WORK/mutants-root"
# S1h "neutral mutant" (#45 item 2): S1d counts a mutant as caught when ANY test fails - a test that only checks
# the source text (a hash of include_str!("lib.rs")) catches every mutant without checking behaviour. Here the
# shipped source gets edits that change its text but not its behaviour - a comment on top of each file and a
# `let _ = <random>u64;` at the start of every function body, the places mutants edit - and the unchanged test
# suite must still pass. A test that fails on a behaviour-preserving edit reads the source, not the behaviour.
neutral_gate() { # <crate dir> <work dir>
  local d="$1" w="$2"
  # part 1 (syntax): spec/test code may not read the shipped source - a test counting tokens of include_str!("lib.rs")
  # survives any neutral edit but still kills mutants. Flagged in spec files and tests/: include_str!/include_bytes!
  # of a .rs path or of a non-literal path, and any string literal naming a .rs file (runtime fs reads).
  "$PY" - "$d" <<'PY' || return 1
import os, re, sys
root = sys.argv[1]
spec = {"tests"}
try:
    for line in open(os.path.join(root, "spec-paths.txt")):
        line = line.strip()
        if line and not line.startswith("#"): spec.add(os.path.normpath(line))
except OSError:
    pass
files = set()
for p in spec:
    full = os.path.join(root, p)
    if os.path.isfile(full) and full.endswith(".rs"): files.add(full)
    elif os.path.isdir(full):
        for d, _, names in os.walk(full):
            files.update(os.path.join(d, n) for n in names if n.endswith(".rs"))
INC = re.compile(r"\binclude_(str|bytes)\s*!\s*[\(\[\{]\s*(\"[^\"]*\")?")
RSLIT = re.compile(r'"[^"\n]*\.rs"')
# include_str!/include_bytes! of source is checked in EVERY .rs file under src/ and tests/ (an inline #[cfg(test)]
# module in a shipped file is test code too); the .rs string-literal rule only in spec files
everything = set(files)
for top in ("src", "tests"):
    for d, _, names in os.walk(os.path.join(root, top)):
        everything.update(os.path.join(d, n) for n in names if n.endswith(".rs"))
bad = []
for p in sorted(everything):
    rel = os.path.relpath(p, root)
    for i, line in enumerate(open(p, encoding="utf-8").read().split("\n"), 1):
        for m in INC.finditer(line):
            if not m.group(2) or m.group(2).endswith('.rs"'): bad.append(f"{rel}:{i}: {line.strip()}")
        if p in files and RSLIT.search(line) and not INC.search(line): bad.append(f"{rel}:{i}: {line.strip()}")
for b in bad: print("NEUTRAL spec reads source text: " + b)
sys.exit(1 if bad else 0)
PY
  rm -rf "$w"; mkdir -p "$w/crate"
  ( cd "$d" && tar --exclude=./target --exclude=./.git -cf - . ) | ( cd "$w/crate" && tar -xf - ) || { echo "NEUTRAL copy failed"; return 2; }
  "$PY" - "$w/crate" <<'PY' || return 2
import os, random, re, sys
root = sys.argv[1]
spec = set()
try:
    for line in open(os.path.join(root, "spec-paths.txt")):
        line = line.strip()
        if line and not line.startswith("#"): spec.add(os.path.normpath(line))
except OSError:
    pass
rng = random.SystemRandom()
edited = bodies = 0
for d, _, names in os.walk(os.path.join(root, "src")):
    for nm in sorted(names):
        if not nm.endswith(".rs"): continue
        p = os.path.join(d, nm); rel = os.path.relpath(p, root)
        if any(rel == q or rel.startswith(q + os.sep) for q in spec): continue
        text = open(p, encoding="utf-8").read()
        # blank comments/strings/chars (same rules as S1g's lexer, kept short here) to find `fn` bodies safely
        code = re.sub(r"//[^\n]*", lambda m: " " * len(m.group()), text)
        code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group()), code, flags=re.S)
        code = re.sub(r'"(?:\\.|[^"\\])*"', lambda m: '"' + " " * (len(m.group()) - 2) + '"', code)
        inserts = []
        for m in re.finditer(r"\bfn\s+\w+", code):
            k, depth = m.end(), 0
            while k < len(code):
                c = code[k]
                if c in "([<": depth += 1
                elif c in ")]>" and not code.startswith("->", k - 1): depth -= 1
                elif c == ";" and depth <= 0: k = -1; break          # declaration without a body
                elif c == "{" and depth <= 0: break
                k += 1
            if k < 0 or k >= len(code): continue
            inserts.append(k + 1)
        for pos in sorted(inserts, reverse=True):
            n = rng.randrange(1, 2**31)
            text = text[:pos] + " " + rng.choice([f"let _ = {n}u64;", f"let _n{n:x} = ();", f"if {n} == 0 {{ let _ = (); }}", f"{{ let _ = [{n}u32; 1]; }}"]) + " " + text[pos:]
        bodies += len(inserts)
        text = f"// neutral edit {rng.randrange(2**63):x}: behaviour unchanged\n" + text
        open(p, "w", encoding="utf-8").write(text); edited += 1
if edited == 0: sys.exit("NEUTRAL no shipped source file to edit")
print(f"NEUTRAL edited {edited} files, {bodies} function bodies")
PY
  ( cd "$w/crate" && CARGO_TARGET_DIR="$w/target" cargo test --locked -q 2>&1 | tail -15; exit "${PIPESTATUS[0]}" ) \
    || { echo "NEUTRAL tests fail on a behaviour-preserving edit: they read the source text, not the behaviour"; return 1; }
  echo "NEUTRAL tests pass on behaviour-preserving edits"
}
run S1h neutral-mutant pass - "$ROOT" neutral_gate "$ROOT" "$WORK/neutral-root"
# S1j (#82, owner decision b): test code may not draw unseeded randomness. A mutant that only a random test can reach
# otherwise gets its S1d verdict by lottery (humantime date.rs:311:16 was caught in ~69 % of runs): the same commit can
# PASS once and FAIL the next time. Test code = `#[cfg(test)]` modules in src/ (from the attribute to the end of the
# file), tests/, benches/. Seeded generators (`StdRng::seed_from_u64(..)`, `SmallRng::seed_from_u64(..)`) are fine.
# Limits (a text scanner, not the compiler): calls generated by macros other than include!, unseeded RNGs re-exported
# through another crate or reached through a dependency renamed in Cargo.toml (package = "rand"), and randomness reached only from library code the tests call are not seen. One package: the crate dir and the targets its Cargo.toml declares, not other workspace members.
# Paths through crate:: or self:: to an imported RNG function (crate::draw()) are not resolved; super::name() is.
seeded_rng_gate() { # <crate dir>
  "$PY" - "$1" <<'PY'
import glob, itertools, os, re, sys
root = sys.argv[1]
# unseeded sources; fastrand's Rng type and seeded constructor Rng::with_seed are allowed, Rng::new()/default() are
# not (Codex P2 on #102), nor `let r: fastrand::Rng = Default::default();` (Codex P2 on #102); a bare generic
# `random::<T>()` is an RNG call only through an RNG import (Codex P2 on #102)
UNSEEDED = re.compile(r'\b(thread_rng\b|rand\s*::\s*rng\b|rand\s*::\s*(?:random|random_range|random_bool|random_ratio|random_iter|fill)\b|(?:try_)?from_entropy\b|(?:try_)?from_os_rng\b|OsRng\b|ThreadRng\s*::\s*default\b|ThreadRng\s*=\s*(?:[({]\s*)*(?:(?:std|core)\s*::\s*default\s*::\s*)?Default\s*::\s*default\b|ThreadRng\s+as\s+(?:(?:::\s*)?(?:std|core)\s*::\s*default\s*::\s*)?Default\s*>|getrandom\s*::\s*(?:fill|fill_uninit|getrandom|u32|u64)\b|fastrand\s*::(?!\s*(?:seed|get_seed)\b)(?!\s*Rng\b(?!\s*::\s*(?:new|default)\b|\s+as\s+(?:(?:std|core)\s*::\s*default\s*::\s*)?Default\s*>|\s*=\s*(?:[({]\s*)*(?:(?:std|core)\s*::\s*default\s*::\s*)?Default\s*::\s*default\b)))')  # `rand :: random()`, `rand:: /* c */ random()` (Codex P2 on #102)
# an item is test code when an attribute marks it: #[test], #[tokio::test], #[rstest], #[test_case(..)], or a
# #[cfg(..)] whose condition names `test` outside not(..) (cfg(test), cfg(all(test, ..)), cfg(any(test, ..)))
TEST_ATTR = re.compile(r'#\[\s*(?:[A-Za-z_]\w*::)*(?:test|rstest|test_case|tokio_test|quickcheck)\b')
CFG_ATTR = re.compile(r'#\[\s*cfg\s*\(')
RAW_ID = re.compile(r'(?<![\w#])r#(?=[A-Za-z_])')
# `<Rng>::new()` is `Rng::new()`: the brackets of a qualified path without `as` become blanks, offsets kept
# (Codex P2 on #102); a turbofish (`Vec::<Rng>::new()`) and a generic (`Vec<Rng>`) keep theirs
ANGLE = re.compile(r'(?<![\w:])<(\s*(?:::\s*)?\w+(?:\s*::\s*\w+)*\s*)>(?=\s*::)')
def norm(src):
    return ANGLE.sub(lambda am: ' ' + am.group(1) + ' ', RAW_ID.sub('  ', mask(src)))

def mask(src):
    """Blank comments (// and nested /* */), string, raw-string and char literals; keep offsets and newlines."""
    out, i, n = list(src), 0, len(src)
    def blank(a, b):
        for k in range(a, b):
            if out[k] != '\n':
                out[k] = ' '
    while i < n:
        c = src[i]
        if src.startswith('//', i):
            j = src.find('\n', i); j = n if j < 0 else j; blank(i, j); i = j
        elif src.startswith('/*', i):
            depth, j = 1, i + 2
            while j < n and depth:
                if src.startswith('/*', j): depth += 1; j += 2
                elif src.startswith('*/', j): depth -= 1; j += 2
                else: j += 1
            blank(i, j); i = j
        elif re.match(r'[bc]?r(#*)"', src[i:i + 40]) and (i == 0 or not (src[i - 1].isalnum() or src[i - 1] == '_')):
            m = re.match(r'[bc]?r(#*)"', src[i:]); close = '"' + m.group(1)  # r"..", br"..", cr".." (Codex P2 on #102)
            j = src.find(close, i + m.end()); j = n if j < 0 else j + len(close); blank(i, j); i = j
        elif c == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == '\\' else 1
            blank(i, min(j + 1, n)); i = j + 1
        elif c == "'":
            m = re.match(r"'(?:\\(?:u\{[0-9a-fA-F]+\}|x[0-9a-fA-F]{2}|.)|[^'\\])'", src[i:])
            if m: blank(i, i + m.end()); i += m.end()
            else: i += 1  # a lifetime
        else:
            i += 1
    t = ''.join(out)
    # `# /* note */ [test]` and `# [test]` are attributes too: move the `#` (and `!`) up to its `[`, keeping offsets
    # and newlines, so every `#[` search sees them (Codex P2 on #102)
    return re.sub(r'#(!?)(\s+)\[', lambda am: am.group(2) + '#' + am.group(1) + '[', t)

def attr_end(t, i):
    """index after the ] closing the attribute that starts at t[i] == '#'"""
    depth, j = 0, i + 1
    while j < len(t):
        if t[j] == '[': depth += 1
        elif t[j] == ']':
            depth -= 1
            if depth == 0: return j + 1
        j += 1
    return len(t)

def top_level_args(body):
    """split an attribute's argument list at the commas outside ( ) and [ ]"""
    out, depth, cur = [], 0, ''
    for ch in body:
        if ch in '([': depth += 1
        elif ch in ')]': depth -= 1
        if ch == ',' and depth == 0:
            out.append(cur.strip()); cur = ''
        else:
            cur += ch
    out.append(cur.strip())
    return out

def is_test_attr(a):
    if TEST_ATTR.match(a): return True
    m = re.match(r'#\[\s*cfg_attr\s*\((.*)\)\s*\]$', a, re.S)
    if m:  # #[cfg_attr(cond, test)]: any attribute it applies that marks test code (Codex P2 on #102)
        return any(is_test_attr('#[' + x + ']') for x in top_level_args(m.group(1))[1:])
    if CFG_ATTR.match(a):
        cond = a[a.index('(') + 1:]
        # drop every not(..) clause with its balanced contents: not(any(test, ..)) holds parentheses (Codex P2 on #102)
        while (nm := re.search(r'\bnot\s*\(', cond)):
            depth, k = 1, nm.end()
            while k < len(cond) and depth:
                depth += {'(': 1, ')': -1}.get(cond[k], 0)
                k += 1
            cond = cond[:nm.start()] + cond[k:]
        return re.search(r'\btest\b', cond) is not None
    return False

def item_end(t, j):
    """offset of the first `{` (the body) or `;` (no body) of the item whose signature starts at j: a ; or { inside
    ( ), [ ] or generic < > (`-> [u8; 32]`, `IntoIter<u64, { 1 + 1 }>`) is part of the signature (Codex P2 on #102)"""
    nest, angle, cb = 0, 0, 0
    while j < len(t):
        ch = t[j]
        # a braced const argument inside generics (`IntoIter<u64, { if 2 > 1 { 2 } else { 1 } }>`) is an expression:
        # its < and > compare, so only its braces are tracked until it closes (Codex P2 on #102)
        if cb:
            cb += (ch == '{') - (ch == '}')
            j += 1
            continue
        generic = False
        if ch == '<':  # the look-behind is done at `<` only, over a bounded window (Codex P2 on #102: quadratic time)
            w = t[max(0, j - 80):j]
            # `IntoIter <u64, { 1 + 1 }>`: the generic list may follow whitespace (Codex P2 on #102)
            pv = w.rstrip()[-1:]
            # `[u64; if 1 < 2 { 2 } else { 3 }]`: after a number literal, or spaced inside ( ) / [ ], `<` compares
            # (Codex P2 on #102)
            cmp = re.search(r'(?<![\w#])\d[\w.]*\s*$', w) or (nest and t[j + 1:j + 2] in (' ', '\t', '\n'))
            generic = bool(pv) and (pv.isalnum() or pv in '_:') and not cmp
        if generic:
            angle += 1
        elif ch == '>' and angle and t[j - 1] not in '-=':
            angle -= 1
        elif ch == '{' and angle:
            cb = 1
        elif ch in '([':
            nest += 1
        elif ch in ')]':
            nest = max(0, nest - 1)
        elif nest == 0 and ch in '{;':
            return j
        j += 1
    return j

def test_spans(t):
    """character spans of the items (fn, mod, impl, ...) marked as test code"""
    spans, i = [], 0
    while True:
        i = t.find('#[', i)
        if i < 0: return spans
        e = attr_end(t, i)
        if is_test_attr(t[i:e]):
            # the item ends at its matching } or, for `mod x;` / `fn f();`, at the first top-level ; before any {
            # (a ; inside ( ) or [ ], as in `-> [u8; 32]`, is part of a type)
            j = item_end(t, e)
            if j < len(t) and t[j] == ';':
                spans.append((i, j + 1)); i = j + 1; continue
            if j < len(t) and t[j] == '{':
                depth, k = 0, j
                while k < len(t):
                    if t[k] == '{': depth += 1
                    elif t[k] == '}':
                        depth -= 1
                        if depth == 0: break
                    k += 1
                spans.append((i, k + 1)); i = k + 1; continue
        i = e

# names an import brings into scope (use rand::{random}; use rand::thread_rng; use rand::prelude::*) are unseeded
# calls too (Codex P2 on #102)
UNSEEDED_FN = ('random', 'random_range', 'random_bool', 'random_ratio', 'random_iter', 'fill', 'thread_rng', 'rng')
USE_RAND = re.compile(r'\buse\s+(?:::\s*)?rand\s*::\s*([^;]*);')  # `use ::rand::..` too (Codex P2 on #102)
# include!("x"), include!(r"x"), include!(r#"x"#) with ( ), [ ] or { } (Codex P2 on #102); the path: inc_path(m)
# comments count as whitespace around the path: include!(/* shared */ "x") (Codex P2 on #102)
_IWS = r'(?:\s|/\*.*?\*/|//[^\n]*\n)*'
INCLUDE = re.compile(r'\binclude' + _IWS + r'!' + _IWS + r'[(\[{]' + _IWS + r'(?:"([^"]+)"|r(#*)"(.*?)"\2)' + _IWS + r'[)\]}]',
                     re.S)
def inc_path(m):
    return m.group(1) if m.group(1) is not None else m.group(3)
# #[path = "x"] and #[path = r"x"], r#"x"#: the path is inc_path(m) (Codex P2 on #102)
# `#[path = ".."]`, or applied conditionally: `#[cfg_attr(test, path = "..")]` (Codex P2 on #102)
PATH_ATTR = re.compile(r'#\[\s*(?:cfg_attr\s*\([^\]]*?,\s*)?path\s*=\s*(?:"([^"]*)"|r(#*)"(.*?)"\2)\s*\)?\s*\]', re.S)
def enclosing(t, pos):
    """the offset of the innermost unclosed ( [ or { before pos, or -1"""
    depth = 0
    for q in range(pos - 1, -1, -1):
        c = t[q]
        if c in ')]}':
            depth += 1
        elif c in '([{':
            if depth == 0:
                return q
            depth -= 1
    return -1


def field_init(t, colon):
    """whether the `:` at colon labels a field initializer of a struct literal (`Holder { rng: value }`), not a type
    annotation: directly in braces, after `{` or `,`, in braces that open no struct, union or enum declaration"""
    if not re.search(r'[{,]\s*\w+\s*$', t[max(0, colon - 80):colon]):
        return False
    op = enclosing(t, colon)
    if op < 0 or t[op] != '{' or re.search(r'[;|]', t[op + 1:colon]):
        return False
    if re.search(r'\b(?:struct|union)\s+\w+[^;{}()]*$', t[max(0, op - 300):op]):
        return False
    outer = enclosing(t, op)
    return not (outer >= 0 and t[outer] == '{' and re.search(r'\benum\s+\w+[^;{}]*$', t[max(0, outer - 300):outer]))


def path_attr(t, src, lo, hi):
    """PATH_ATTR among the attributes at [lo, hi), comments between their tokens ignored
    (`# /* c */ [path = "x.inc"]`): the masked text gives the attribute's head, the source its string at the same
    offsets (Codex P2 on #102)"""
    # the head stops at `=`: the masked string is blanks, which a trailing \s* would swallow
    for am in re.finditer(r'#\[\s*(?:cfg_attr\s*\([^\]]*?,\s*)?path\s*=', t[lo:hi]):
        q = lo + am.end()
        pm = PATH_ATTR.match(t[lo + am.start():q] + src[q:hi])
        if pm:
            return pm
    return PATH_ATTR.search(src[lo:hi])
# getrandom and fastrand: every imported function draws OS entropy or the unseeded global generator; fastrand::Rng (the
# type, seeded through Rng::with_seed) is not (Codex P2 on #102)
USE_ENTROPY = re.compile(r'\buse\s+(?:::\s*)?(getrandom|fastrand)\s*::\s*([^;]*);')
ENTROPY_GLOB = {'getrandom': ('fill', 'fill_uninit', 'getrandom', 'u32', 'u64'),
                'fastrand': ('bool', 'char', 'f32', 'f64', 'i8', 'i16', 'i32', 'i64', 'i128', 'isize', 'u8', 'u16', 'u32',
                             'u64', 'u128', 'usize', 'alphabetic', 'alphanumeric', 'lowercase', 'uppercase', 'digit',
                             'shuffle', 'choice', 'choose_multiple', 'fill')}
def module_blocks(t):
    """(start, end) of every inline `mod name { .. }` body"""
    out = []
    for im in re.finditer(r'\bmod\s+(?:r#)?\w+\s*\{', t):
        depth, k = 0, im.end() - 1
        while k < len(t):
            if t[k] == '{': depth += 1
            elif t[k] == '}':
                depth -= 1
                if depth == 0: break
            k += 1
        out.append((im.start(), k + 1))
    return out

def brace_blocks(t):
    """(start, end) of every { .. } block: modules, fn bodies, inner blocks"""
    out, stack = [], []
    for k, ch in enumerate(t):
        if ch == '{':
            stack.append(k)
        elif ch == '}' and stack:
            out.append((stack.pop(), k + 1))
    return out

def split_top(s):
    """s split at commas outside ( ) [ ] { } < >"""
    parts, depth, cur, i = [], 0, '', 0
    while i < len(s):
        ch = s[i]
        if s.startswith('->', i):
            cur += '->'; i += 2; continue
        if ch in '([{<': depth += 1
        elif ch in ')]}>': depth -= 1
        if ch == ',' and depth == 0:
            parts.append(cur); cur = ''
        else:
            cur += ch
        i += 1
    return parts + [cur]

def use_items(st, globs=False):
    """[(source path, bound name)] of a `use` statement, groups flattened: `use a::{b, c as d};` gives
    [(a::b, b), (a::c, d)]; with globs, `a::*` items too, as (a::*, *)"""
    um = re.match(r'\s*(?:pub(?:\s*\([^)]*\))?\s+)?use\s+(.*?);?\s*$', st, re.S)
    if not um:
        return []
    out = []
    def walk(pre, x):
        x = x.strip()
        g = re.fullmatch(r'((?:[\w\s]*::\s*)*)\{(.*)\}', x, re.S)
        if g:
            for it in split_top(g.group(2)):
                walk(pre + re.sub(r'\s', '', g.group(1)), it)
            return
        im = re.fullmatch(r'((?:[\w\s]*::\s*)*\w+)(?:\s+as\s+(\w+))?', x)
        if im:
            path = pre + re.sub(r'\s', '', im.group(1))
            out.append((path, im.group(2) or path.split('::')[-1]))
        elif globs and re.fullmatch(r'(?:[\w\s]*::\s*)*\*', x):
            out.append((pre + re.sub(r'\s', '', x), '*'))
    walk('', um.group(1))
    return out

def use_stmts(t):
    """(offset, statement) of every use / extern crate; a leading group `use {a::b, c};` (or `use ::{..}`) is split
    into one `use a::b;` per item, so grouping cannot hide an import (Codex P2 on #102)"""
    def expand(st):
        g = re.fullmatch(r'((?:pub(?:\s*\([^)]*\))?\s+)?use\s+)(?:::\s*)?\{(.*)\}\s*;', st, re.S)
        if not g:
            return [st]
        return [x for it in split_top(g.group(2)) if it.strip() for x in expand(g.group(1) + it.strip() + ';')]
    # an import compiled out of the test build binds nothing there (`#[cfg(not(test))] use rand::random;` beside
    # `#[cfg(test)] use fixed::random;`) (Codex P2 on #102)
    offs = off_spans(t)
    return [(u.start(), x) for u in re.finditer(r'(?:\bpub(?:\s*\([^)]*\))?\s+)?\b(?:use(?!\s*<)|extern\s+crate)\b[^;]*;', t)
            if not any(a <= u.start() < b for a, b in offs) for x in expand(u.group(0))]

def cfg_eval(pred):
    """three-valued cfg predicate in the test build: True, False, or None when it depends on anything but `test`
    (features, target, ..)"""
    pred = pred.strip()
    if re.fullmatch(r'test', pred):
        return True
    fm = re.fullmatch(r'(not|all|any)\s*\((.*)\)', pred, re.S)
    if not fm:
        return None
    args, depth, cur = [], 0, ''
    for ch in fm.group(2):
        if ch == ',' and depth == 0:
            args.append(cur); cur = ''
            continue
        depth += (ch == '(') - (ch == ')')
        cur += ch
    if cur.strip():
        args.append(cur)
    vals = [cfg_eval(a) for a in args]
    if fm.group(1) == 'not':
        return None if len(vals) != 1 or vals[0] is None else not vals[0]
    if fm.group(1) == 'all':
        return False if False in vals else (None if None in vals else True)
    return True if True in vals else (None if None in vals else False)

def cfg_true(attr):
    """a #[cfg(..)] attribute certainly true in the test build (`cfg(test)`, `cfg(all(test))`, `cfg(any(test, x))`);
    a cfg_attr or a predicate that depends on anything else is not (Codex P2 on #102)"""
    cm = re.fullmatch(r'#\[\s*cfg\s*\((.*)\)\s*\]', attr.strip(), re.S)
    if cm:
        return cfg_eval(cm.group(1)) is True
    # a cfg_attr that applies no cfg (`#[cfg_attr(test, allow(dead_code))]`) cannot remove the item, whatever its
    # predicate (Codex P2 on #102)
    am = re.fullmatch(r'#\[\s*cfg_attr\s*\((.*)\)\s*\]', attr.strip(), re.S)
    return bool(am) and not re.search(r'\bcfg(?:_attr)?\s*\(', am.group(1))

def cfg_off(t, at):
    """an item at `at` certainly not compiled in the test build: a #[cfg(..)] whose predicate is false with `test` set
    (`not(test)`, `all(not(test), ..)`); `cfg(all(test))`, feature-dependent cfgs and cfg_attr keep it (Codex P2 on
    #102)"""
    am = re.search(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?$', t[max(0, at - 400):at])
    if not am:
        return False
    if any(cfg_eval(x) is False for x in re.findall(r'#\[\s*cfg\s*\((.*?)\)\s*\]', am.group(1), re.S)):
        return True
    # `#[cfg_attr(test, cfg(not(test)))]`: a cfg_attr whose predicate is certainly true applies its attributes, and a
    # false cfg among them compiles the item out (Codex P2 on #102)
    for body in re.findall(r'#\[\s*cfg_attr\s*\((.*?)\)\s*\]', am.group(1), re.S):
        parts, depth, cur = [], 0, ''
        for ch in body:
            if ch == ',' and depth == 0:
                parts.append(cur)
                cur = ''
                continue
            depth += (ch == '(') - (ch == ')')
            cur += ch
        parts.append(cur)
        if len(parts) > 1 and cfg_eval(parts[0]) is True and any(
                (cm := re.fullmatch(r'\s*cfg\s*\((.*)\)\s*', x, re.S)) and cfg_eval(cm.group(1)) is False
                for x in parts[1:]):
            return True
    return False

def crate_aliases(t, blocks, stmts):
    """[(alias, crate, scope start, scope end)] for `use rand as entropy;` / `extern crate rand as entropy;`, each scoped
    to its innermost enclosing block like any use (Codex P2 on #102)"""
    pending = []
    # every `use .. as name;` binding is kept, the crate None for a non-RNG one, so a nearer `use crate::fixed as entropy;`
    # hides an outer RNG alias (Codex P2 on #102); `use rand::{self as entropy};` renames the crate too (Codex P2 on #102)
    out = []
    for at, st in stmts:
        # a compiled-out import binds nothing in the test build, so it cannot hide an active alias (Codex P2 on #102)
        if cfg_off(t, at):
            continue
        st = re.sub(r'\br#(?=\w)', '', st)
        inner = [(a, b) for a, b in blocks if a < at < b]
        a, b = max(inner) if inner else (-1, len(t))
        cm = re.search(r'\bextern\s+crate\s+(rand|fastrand|getrandom)\s+as\s+(\w+)\s*;', st)
        if cm:
            out.append((cm.group(2), cm.group(1), a, b))
            continue
        for src, bound in use_items(st):
            path = re.sub(r'::self$', '', src.lstrip(':'))
            out.append((bound, path if path in ('rand', 'fastrand', 'getrandom') else None, a, b))
            pending.append((len(out) - 1, path, at))
    # a local `mod entropy { .. }` / `mod entropy;` binds the name too and hides an outer crate alias (Codex P2 on #102)
    for fm in re.finditer(r'\bmod\s+(\w+)\s*[{;]', t):
        if cfg_off(t, fm.start()):
            continue
        inner = [(a, b) for a, b in blocks if a < fm.start() < b]
        a, b = max(inner) if inner else (-1, len(t))
        out.append((fm.group(1), None, a, b))
    # `use entropy as source;` through an RNG alias in scope chains the crate identity, whatever the order of the
    # declarations (imports are in scope throughout their block) (Codex P2 on #102)
    for _ in range(len(pending)):
        changed = False
        for i, path, at in pending:
            if out[i][1] or '::' in path:
                continue
            near = max(((x, cr) for al, cr, x, y in out if al == path and x < at < y), default=None, key=lambda e: e[0])
            if near and near[1]:
                out[i] = (out[i][0], near[1], out[i][2], out[i][3])
                changed = True
        if not changed:
            break
    return out

def resolve_aliases(at, st, aliases):
    """`use entropy::random as draw;` read as `use rand::random as draw;` where a crate alias entropy is in scope at at
    (Codex P2 on #102)"""
    vis = {al: cr for al, cr, a, b in sorted(aliases, key=lambda x: x[2]) if a < at < b}
    vis = {al: cr for al, cr in vis.items() if cr}  # the nearest binding of each name decides (Codex P2 on #102)
    if not vis:
        return st
    # `use entropy as source;` renames the crate again: rewritten too, so source::random() is an RNG path
    # (Codex P2 on #102)
    return re.sub(r'\buse(\s+)(?:::\s*)?(' + '|'.join(map(re.escape, vis)) + r')(\s*::|\s+as\b)',
                  lambda um: 'use' + um.group(1) + vis[um.group(2)] + um.group(3), st)

DEFAULT_PATH = r'(?:(?:std|core)\s*::\s*default\s*::\s*)?Default'

def fast_ctor(x):
    """fastrand's unseeded constructors of the Rng type named x: x::new(), x::default(), and the type-directed
    `let r: x = Default::default();` / `<x as Default>::default()` (Codex P2 on #102); with_seed stays allowed"""
    # a wrapped initializer (`let r: x = { Default::default() };`, `= (Default::default())`) is the same constructor
    # (Codex P2 on #102)
    return (x + r'\s*::\s*(?:new|default)|' + x + r'\s*=\s*(?:[({]\s*)*' + DEFAULT_PATH + r'\s*::\s*default|'
            + x + r'\s+as\s+' + DEFAULT_PATH + r'\s*>\s*::\s*default')

def imported_unseeded(t):
    """[(scope start, scope end, names)]: a `use` reaches its innermost enclosing block (module, fn body, inner block),
    or the whole file (Codex P2 on #102: an alias in production code must not turn a test's own function into an RNG
    call)"""
    blocks, scoped = brace_blocks(t), []
    stmts = use_stmts(t)
    # `type Generator = fastrand::Rng;` names the RNG type as `use fastrand::Rng as Generator;` would, so its unseeded
    # constructors (`Generator::new()`) are found the same way (Codex P2 on #102)
    # so is `use fastrand::Rng; type Generator = Rng;`: a head imported from an RNG crate resolves to its full path
    # (Codex P2 on #102)
    rngpath = []  # (scope start, scope end, name, full path)
    for upos, st in stmts:
        # an import compiled out of the test build binds nothing there (Codex P2 on #102)
        if any(a <= upos < b for a, b in off_spans(t)):
            continue
        uin = [(a, b) for a, b in blocks if a < upos < b]
        ua, ub = max(uin) if uin else (0, len(t))
        um = re.fullmatch(r'\s*(?:pub(?:\s*\([^)]*\))?\s+)?use\s+(?:::\s*)?((?:rand|fastrand|getrandom)(?:\s*::\s*\w+)*)'
                          r'\s*(?:::\s*\{([^{}]*)\})?(?:\s+as\s+(\w+))?\s*;\s*', st)
        if not um:
            continue
        base = re.sub(r'\s+', '', um.group(1))
        if um.group(2) is None:
            rngpath.append((ua, ub, um.group(3) or base.split('::')[-1], base))
        else:
            for it in um.group(2).split(','):
                im = re.fullmatch(r'\s*((?:\w+\s*::\s*)*\w+)(?:\s+as\s+(\w+))?\s*', it)
                if im and im.group(1) != 'self':
                    full = base + '::' + re.sub(r'\s+', '', im.group(1))
                    rngpath.append((ua, ub, im.group(2) or full.split('::')[-1], full))
    # aliases chain (`type A = Rng; type B = A;`): each resolved alias binds its name in its own block, and the pass
    # repeats until no alias resolves anew (Codex P2 on #102)
    tdefs, done = [], set()
    while True:
        grew = False
        for tm in re.finditer(r'\btype\s+(\w+)\s*=\s*((?:::\s*)?(?:\w+\s*::\s*)*\w+)\s*;', t):
            if tm.start() in done:
                continue
            rhs = re.sub(r'\s+', '', tm.group(2)).lstrip(':')
            head, _, rest = rhs.partition('::')
            # the import must be in scope at the alias: its block encloses it, the innermost one deciding
            vis = [(a, full) for a, b, nm, full in rngpath if nm == head and a <= tm.start() < b]
            if head in ('rand', 'fastrand', 'getrandom'):
                full = rhs
            elif vis:
                full = max(vis)[1] + ('::' + rest if rest else '')
            else:
                continue
            done.add(tm.start())
            grew = True
            tdefs.append((tm.start(), 'use ' + full + ' as ' + tm.group(1) + ';'))
            tin = [(a, b) for a, b in blocks if a < tm.start() < b]
            ta, tb = max(tin) if tin else (0, len(t))
            rngpath.append((ta, tb, tm.group(1), full))
        if not grew:
            break
    stmts = sorted(stmts + tdefs, key=lambda x: x[0])
    # `use rand as entropy; use entropy::random as draw;`: an import through a crate alias is an import from the crate
    # itself (Codex P2 on #102)
    # each alias resolves only where it is in scope (Codex P2 on #102)
    calias = crate_aliases(t, blocks, stmts)
    if calias:
        stmts = [(p, resolve_aliases(p, st, calias)) for p, st in stmts]
    def local_mod(pos, st):
        """`use rand::random as draw;` where a local `mod rand` is the nearest binding of rand: the module's item, not
        the crate's (Codex P2 on #102); `use ::rand::..` names the crate always"""
        hm = re.search(r'\buse\s+(rand|fastrand|getrandom)\b', st)
        if not hm:
            return False
        near = max(((a, cr) for al, cr, a, b in calias if al == hm.group(1) and a < pos < b), default=None,
                   key=lambda e: e[0])
        if not near or near[1] is not None:
            return False
        # the module must really bind the name at the import: not compiled out by a #[cfg(..)], and not in an
        # ancestor module whose items do not reach this child (Codex P2 on #102)
        class Pos:
            def start(self): return pos
        return mod_shadowed(t, blocks, Pos(), hm.group(1))
    for pos, st in stmts:
        m = USE_RAND.search(st)
        if not m or local_mod(pos, st):
            continue
        names = set()
        # raw identifiers: `random as r#gen` binds gen, called as r#gen() (Codex P2 on #102); name_pattern
        # matches the bare name after the `#`
        body = re.sub(r'\br#(?=\w)', '', m.group(1))
        if re.search(r'(^|[{,\s])(prelude\s*::\s*)?\*', body):
            names.update(UNSEEDED_FN)
        for nm in UNSEEDED_FN:
            if re.search(r'(^|[{,:\s])' + nm + r'\s*(?:[},]|$)', body):
                names.add(nm)
        # `random as draw` binds draw; random stays bound only if another item (`random`, a glob) brings it, which the
        # loop above decided (Codex P2 on #102: `use rand::{random, random as draw}` binds both)
        for nm, alias in re.findall(r'\b(' + '|'.join(UNSEEDED_FN) + r')\s+as\s+(\w+)', body):
            names.add(alias)
        # rand::rngs::OsRng renamed: its uses draw OS entropy (Codex P2 on #102)
        names.update(re.findall(r'\bOsRng\s+as\s+(\w+)', body))
        # ThreadRng imported as itself gets the same default-constructor patterns as a renamed one (Codex P2 on #102)
        trng = re.findall(r'\bThreadRng\s+as\s+(\w+)', body)
        if re.search(r'(^|[{,:\s])ThreadRng\s*(?:[},]|$)', body):
            trng.append('ThreadRng')
        # ThreadRng::default() is the thread-local generator of rand::rng(), renamed or not (Codex P2 on #102)
        # and so is `let r: Local = Default::default();` / `<Local as Default>::default()` (Codex P2 on #102)
        # the initializer may be wrapped (`let r: Local = { Default::default() };`) (Codex P2 on #102)
        names.update(x + r'\s*::\s*default|' + x + r'\s*=\s*(?:[({]\s*)*' + DEFAULT_PATH + r'\s*::\s*default|' + x + r'\s+as\s+'
                     + DEFAULT_PATH + r'\s*>\s*::\s*default' for x in trng)
        if names:
            inner = [(a, b) for a, b in blocks if a < pos < b]
            a, b = max(inner) if inner else (0, len(t))
            scoped.append((a, b, names))
    for pos, st in stmts:
        m = USE_ENTROPY.search(st)
        if not m or local_mod(pos, st):
            continue
        crate, body = m.group(1), re.sub(r'\br#(?=\w)', '', m.group(2))  # raw aliases, as for rand (Codex P2 on #102)
        names = set()
        if re.search(r'(^|[{,\s])\*', body):
            names.update(ENTROPY_GLOB[crate])
            if crate == 'fastrand':
                names.add(fast_ctor('Rng'))  # the glob brings Rng too (Codex P2 on #102)
        for item in re.split(r'[{},]', body):
            item = item.strip()
            mm = re.fullmatch(r'(\w+)(?:\s+as\s+(\w+))?', item)
            if mm and mm.group(1) == 'Rng' and crate == 'fastrand':
                names.add(fast_ctor(mm.group(2) or 'Rng'))  # with_seed and the type stay allowed
            elif mm and mm.group(1) not in ('Rng', 'self', '_', 'seed', 'get_seed') \
                    and (crate != 'getrandom' or mm.group(1) in ENTROPY_GLOB['getrandom']):  # not getrandom::Error
                names.add(mm.group(2) or mm.group(1))
        if names:
            inner = [(a, b) for a, b in blocks if a < pos < b]
            a, b = max(inner) if inner else (0, len(t))
            scoped.append((a, b, names))
    # the crate itself renamed: `use rand as r;` (scoped like any use) or `extern crate rand as r;` (whole crate)
    # makes r::random() and r::thread_rng() unseeded calls too (Codex P2 on #102)
    # `use rand::{self as r, Rng};` renames the crate the same way (Codex P2 on #102); fastrand and getrandom renamed
    # the same way reach their entropy functions (and fastrand's unseeded Rng constructors) (Codex P2 on #102)
    crate_fns = {'rand': '(?:' + '|'.join(UNSEEDED_FN) + ')',
                 'fastrand': '(?:' + '|'.join(ENTROPY_GLOB['fastrand']) + '|' + fast_ctor('Rng') + ')',
                 'getrandom': '(?:' + '|'.join(ENTROPY_GLOB['getrandom']) + ')'}
    # `use rand as r#gen;`: raw identifiers normalized here too (Codex P2 on #102)
    for pos, st, m in ((p, st, re.search(r'\b(use|extern\s+crate)\s+(?:::\s*)?(rand|fastrand|getrandom)\s+as\s+(\w+)\s*;'
                                 r'|\b(use)\s+(?:::\s*)?(rand|fastrand|getrandom)\s*::\s*\{[^;]*?(?<![\w:])self\s+as\s+(\w+)',
                                 re.sub(r'\br#(?=\w)', '', st))) for p, st in stmts):
        if not m:
            continue
        crate = m.group(2) or m.group(5)
        # read from this expanded statement: the statements of one leading group share an offset (Codex P2 on #102)
        aliases = {m.group(3)} if m.group(3) else \
            set(re.findall(r'(?<![\w:])self\s+as\s+(\w+)', re.sub(r'\br#(?=\w)', '', st)))
        if not aliases:
            continue
        # every `self as x` of a group renames the crate: `use rand::{self as a, self as b};` (Codex P2 on #102)
        names = {al + r'\s*::\s*' + crate_fns[crate] for al in aliases}
        inner = [(a, b) for a, b in blocks if a < pos < b] if (m.group(1) or m.group(4)) == 'use' else []
        a, b = max(inner) if inner else (0, len(t))
        scoped.append((a, b, names))
    return scoped

ROOTS = set()  # crate root files declared in Cargo.toml (filled before the scan)
# files loaded through #[path = ".."]: like mod.rs, their child modules lie beside them (Codex P2 on #102)
PATH_LOADED = set()
def module_dir(path, beside=None):
    """directory of this file's child modules: its own directory for a crate root (lib.rs, main.rs, mod.rs, a declared
    target path, a file directly in tests/, benches/, examples/, src/bin/); src/a/ for src/a.rs. beside: how the
    declaration that loads this file named it, True for #[path] (children beside it), False for the default name;
    the same file may be loaded both ways, each with its own child directory (Codex P2 on #102). None (a file the
    directory walk reaches) falls back to whether any #[path] declaration loads it"""
    if beside:
        return os.path.dirname(path)
    d, stem = os.path.dirname(path), os.path.splitext(os.path.basename(path))[0]
    rel = os.path.relpath(d, root).replace(os.sep, '/')
    # lib.rs / main.rs is a root only where Cargo looks for one (src/lib.rs, src/main.rs, <dir>/main.rs of a
    # multi-file test, bench, example or bin), not as a module file deeper in the tree (Codex P2 on #102)
    up = rel.rsplit('/', 1)[0] if '/' in rel else '.'  # rel's parent; d may be relative (root = .)
    if stem == 'mod' or os.path.normpath(path) in ROOTS or (beside is None and os.path.normpath(path) in PATH_LOADED) or rel in ('tests', 'benches', 'examples', 'src/bin') \
            or (rel == 'src' and stem in ('lib', 'main')) \
            or (stem == 'main' and up in ('tests', 'benches', 'examples', 'src/bin')):
        return d
    return os.path.join(d, stem)

def inline_modules(t, src=None):
    """(start, end, dir) of every inline `mod name { .. }`: a child declared inside it lives under name/, or under the
    directory a #[path = ".."] on the inline module names (read from src; the string is masked in t)"""
    inline = []
    for im in re.finditer(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?\bmod\s+(?:r#)?(\w+)\s*\{', t):
        depth, k = 0, im.end() - 1
        while k < len(t):
            if t[k] == '{': depth += 1
            elif t[k] == '}':
                depth -= 1
                if depth == 0: break
            k += 1
        name = im.group(2)
        pm = path_attr(t, src, im.start(1), im.end(1)) if src else None
        # a conditional override is weighed like a `mod x;` one (Codex P2 on #102): [dir, ..] every directory it may be
        choice = path_choice(pm)
        inline.append((im.start(), k + 1, {'override': [inc_path(pm) if pm else name], 'default': [name],
                                           'both': [inc_path(pm) if pm else name, name]}[choice]))
    return inline

def path_choice(pm):
    """which file a #[path] match selects in a test build: 'override' (none, plain #[path], or a cfg_attr predicate on
    under test), 'default' (a predicate off under test: not(test)), or 'both' (a predicate on features)"""
    cm = re.match(r'#\[\s*cfg_attr\s*\((.*)\)\s*\]$', pm.group(0), re.S) if pm else None
    if not cm:
        return 'override'
    pred = top_level_args(cm.group(1))[0].strip()
    # only a predicate sure to hold under test (`test`, `any(.., test, ..)`) selects the override alone; a conjunction
    # with features (`all(test, feature = "x")`) may be off, so both files are scanned (Codex P2 on #102)
    am = re.fullmatch(r'any\s*\((.*)\)', pred, re.S)
    if pred == 'test' or (am and any(x.strip() == 'test' for x in top_level_args(am.group(1)))):
        return 'override'
    # only a predicate sure to fail under test (`not(test)`, `all(.., not(test), ..)`) selects the default alone; a
    # disjunction such as any(not(test), feature = "x") may still hold, so both files are scanned (Codex P2 on #102)
    nt = lambda x: re.fullmatch(r'not\s*\(\s*test\s*\)', x.strip()) is not None
    lm = re.fullmatch(r'all\s*\((.*)\)', pred, re.S)
    if nt(pred) or (lm and any(nt(x) for x in top_level_args(lm.group(1)))):
        return 'default'
    return 'both'

OFFS = {}
def off_spans(t):
    """(start, end) of every item or statement certainly compiled out of the test build: its cfg attributes make
    cfg_off true (`#[cfg(not(test))] fn prod() { .. }`, `#[cfg(not(test))] mod prod;`); it runs to the end of its
    { .. } body or its ; (Codex P2 on #102)"""
    if t in OFFS:
        return OFFS[t]
    ends, offs = dict(brace_blocks(t)), []
    for am in re.finditer(r'#\[\s*cfg(?:_attr)?\s*\(', t):
        s0 = re.compile(r'(?:#\[[^\]]*\]\s*)+(?:pub(?:\s*\([^)]*\))?\s+)?').match(t, am.start()).end()
        if not cfg_off(t, s0):
            continue
        # the signature may hold braces of its own (`-> IntoIter<u64, { 1 + 1 }>`): item_end skips them to the body
        # (Codex P2 on #102)
        j = item_end(t, s0)
        if j < len(t) and t[j] == ';':
            offs.append((s0, j + 1))
        elif j < len(t) and t[j] == '{':
            offs.append((s0, ends.get(j, j + 1)))
    # an inner `#![cfg(not(test))]` compiles out its whole enclosing module or file (Codex P2 on #102)
    for im in re.finditer(r'#!\[\s*cfg\s*\((.*?)\)\s*\]', t, re.S):
        if cfg_eval(im.group(1)) is False:
            holder = [(a, b) for a, b in brace_blocks(t) if a < im.start() < b]
            offs.append(max(holder) if holder else (0, len(t)))
    OFFS[t] = offs
    return offs

def mod_children(path, src, t, spans, whole, want_off=False, sub=None):
    """(file, inherits test context) of the out-of-line modules `mod x;`: True when declared inside test code (or
    anywhere in a whole test file), so the file is test code in full; False otherwise (only its test items count).
    A #[path = ".."] among the declaration's attributes, in any order, replaces the default x.rs / x/mod.rs; its string
    is masked in t, so it is read from src at the same offset (the attributes were matched in t: code, not comments)."""
    out, inline = [], inline_modules(t, src)
    sub = sub or module_dir(path)
    # `mod r#type;` loads type.rs: the raw prefix is no part of the file name (Codex P2 on #102)
    for m in re.finditer(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+(?:r#)?(\w+)\s*;', t):
        # the module name lies inside the test item even when #[path] comes before #[cfg(test)]. A module declared
        # outside test code is followed too (Codex P2 on #102: under a custom [lib] path no directory walk reaches it),
        # but only its test-marked items are scanned
        # a declaration compiled out of the test build, or inside an item that is, loads no file there
        # (`#[cfg(not(test))] #[path = "../prod.inc"] mod prod;`) (Codex P2 on #102)
        # want_off: only the declarations compiled out, whose files the directory walk then skips
        if any(a <= m.start(2) < b for a, b in off_spans(t)) != want_off:
            continue
        inherit = whole or any(a <= m.start(2) < b for a, b in spans)
        name = m.group(2)
        pm = path_attr(t, src, m.start(1), m.end(1))
        # #[cfg_attr(pred, path = "..")]: the override holds in a test build only when pred does; one that is off under
        # test (not(test)) leaves the default file; one that depends on features scans both (Codex P2 on #102). Each
        # enclosing inline module may itself lie in more than one directory
        choice, cands, bes = path_choice(pm), [], {}
        for enclosing in itertools.product(*[ds for a, b, ds in sorted(inline) if a < m.start(2) < b]):
            if pm and choice != 'default':
                # top level: relative to this file's directory; inside inline modules: to their module directory
                base = os.path.join(sub, *enclosing) if enclosing else os.path.dirname(path)
                cands.append(os.path.normpath(os.path.join(base, inc_path(pm))))
                bes[cands[-1]] = True
                if not want_off:
                    PATH_LOADED.add(cands[-1])
            if not pm or choice != 'override':
                dbase = os.path.join(sub, *enclosing)
                cands += [os.path.join(dbase, name + '.rs'), os.path.join(dbase, name, 'mod.rs')]
        out.extend((c, inherit, m.start(2), bes.get(c, False)) for c in dict.fromkeys(cands) if os.path.isfile(c))
    return out

def include_children(path, src, t, spans, whole):
    """(file, inherits test context) of include!("x") (relative to this file): inside test code the included source is
    test code in full; elsewhere only its test-marked items count (Codex P2 on #102: no directory walk reaches it)"""
    out = []
    for m in INCLUDE.finditer(src):
        if t[m.start():m.start() + 7] != 'include':
            continue  # inside a comment or string literal: not compiled
        if any(a <= m.start() < b for a, b in off_spans(t)):
            continue  # compiled out of the test build (Codex P2 on #102)
        inherit = whole or any(a <= m.start() < b for a, b in spans)
        c = os.path.normpath(os.path.join(os.path.dirname(path), inc_path(m)))
        if os.path.isfile(c):
            ROOTS.add(c)  # its `mod x;` children resolve beside it, not under a directory named after it
            out.append((c, inherit, m.start()))
    return out

def param_binds(params, name, typed=True):
    """name is bound by one of the parameters: it appears in a parameter's pattern (before its top-level `:`), not in
    its type, so `cb: fn(name: u64)` binds only cb (Codex P2 on #102). Closure parameters may be untyped (typed=False)"""
    for part in split_top(params):
        pd, cut = 0, None if typed else len(part)
        for j, ch in enumerate(part):
            if ch in '([{<': pd += 1
            elif ch in ')]}>': pd -= 1
            elif ch == ':' and pd == 0 and part[j + 1:j + 2] != ':' and part[j - 1:j] != ':':
                cut = j; break
        # `Struct { name: pat }`: name is a field label there, pat is the binding (Codex P2 on #102)
        if cut is not None and re.search(r'(?<![\w.:])' + re.escape(name) + r'\b(?!\s*:)', part[:cut]):
            return True
    return False

CLOSURES = {}
def closure_shadowed(t, blocks, lo, m):
    """a closure parameter `|name| ..` / `|name: T| ..` binds the name in that closure's body: a { } block, or the
    expression up to the first , ; or unmatched closing bracket (Codex P2 on #102)"""
    # also a match arm's closure `pat => |name: T| ..` (Codex P2 on #102)
    # and an async closure `async |name: T| ..` (Codex P2 on #102)
    # and a borrowed closure `&|name: T| ..` / `&mut |name: T| ..` (Codex P2 on #102)
    # the closure heads are indexed once per text, not rescanned from lo for every reference (Codex P2 on #102)
    if t not in CLOSURES:
        CLOSURES[t] = [(cm.start(), cm.end(), cm.group(1)) for cm in re.finditer(
            r'(?:(?<=[=(,{;\[&])|(?<==>)|\bmove\b|\breturn\b|\basync\b|\bmut\b)\s*\|([^|]*)\|', t)]
    for cs, ce, params in CLOSURES[t]:
        if cs < lo:
            continue
        if ce > m.start():
            break
        if not param_binds(params, m.group(1), typed=False):
            continue
        k = ce
        while k < len(t) and t[k] in ' \t\n':
            k += 1
        if t.startswith('->', k):  # |x| -> T { .. }: the body is the block
            k = t.find('{', k)
        if 0 <= k < len(t) and t[k] == '{':
            if any(a == k and a < m.start() < b for a, b in blocks):
                return True
            continue
        depth, j = 0, k
        while j < m.start():
            # a turbofish's generic arguments are one unit: the comma in pair::<u8, u64>(..) ends nothing
            # (Codex P2 on #102)
            tf = re.match(r'::\s*<', t[j:j + 40])
            if tf:
                g, j = 1, j + tf.end()
                while j < m.start() and g:
                    if t[j] == '<': g += 1
                    elif t[j] == '>' and t[j - 1] != '-': g -= 1
                    elif t[j] in ';{}': break
                    j += 1
                continue
            if t[j] in '([{': depth += 1
            elif t[j] in ')]}':
                if depth == 0: break
                depth -= 1
            elif t[j] in ',;' and depth == 0: break
            j += 1
        if j >= m.start():
            return True
    return False

FN_PARAMS = {}
def param_shadowed(t, blocks, lo, m):
    """a parameter `name: T` of an enclosing fn binds the name throughout that fn's body (Codex P2 on #102)"""
    # the fns whose parameters bind the name are indexed once per text and name (Codex P2 on #102)
    key = (t, m.group(1))
    if key not in FN_PARAMS:
        got = []
        for fm in re.finditer(r'\bfn\s+\w+\s*(?:<[^{;]*?>\s*)?\(', t):
            depth, k = 1, fm.end()
            while k < len(t) and depth:
                if t[k] in '([{': depth += 1
                elif t[k] in ')]}': depth -= 1
                k += 1
            if depth or not param_binds(t[fm.end():k - 1], m.group(1)):
                continue
            body = item_end(t, k)  # past the return type and where clause; a fn without a body (;) has none
            if body >= len(t) or t[body] != '{':
                continue
            got.append((fm.start(), k, body))
        FN_PARAMS[key] = got
    for fs, k, body in FN_PARAMS[key]:
        if fs < lo or k > m.start():
            continue
        if any(a == body and a < m.start() < b for a, b in blocks):
            return True
    return False

PAT_HEADS = {}
def pattern_shadowed(t, blocks, lo, m):
    """`for pat in ..`, `if let pat = ..`, `while let pat = ..` bind the names of pat in their body (Codex P2 on #102)"""
    # the pattern heads are indexed once per text (Codex P2 on #102)
    if t not in PAT_HEADS:
        PAT_HEADS[t] = [(pm.start(), pm.end(), pm.group('l') is not None) for pm in re.finditer(
            r'\b(?:(?P<f>for\s+(?!<))|(?P<l>(?:(?:if|while)\s+|&&\s*)let\s+))', t)]
    for ps, pe, is_let in PAT_HEADS[t]:
        if ps < lo:
            continue
        if pe > m.start():
            break
        if not is_let:
            # a loop pattern may hold braces (`for Config { draw } in ..`): up to its top-level `in` (Codex P2 on #102)
            k = for_pattern_end(t, pe)
            if k < 0:
                continue
            pat, after = t[pe:k], k + 2
        else:
            # a let pattern may hold braces (`Some(Config { draw })`): up to its top-level `=` (Codex P2 on #102)
            eq = let_pattern_end(t, pe)
            if eq < 0:
                continue
            pat, after = t[pe:eq], eq + 1
        if not param_binds(pat, m.group(1), typed=False):
            continue
        body = cond_body(t, after)
        if body < len(t) and t[body] == '{' and any(a == body and a < m.start() < b for a, b in blocks):
            return True
        # a let-chain `if let pat = e && cond {`: pat binds in the later operands too (Codex P2 on #102)
        # the && must separate the chain's operands at top level: one inside the initializer's own brackets
        # (`= (a && b).then(|| draw())`) does not bring the binding into scope (Codex P2 on #102)
        if is_let and m.start() < body and top_level_and(t, after, m.start()):
            return True
    return False

def cond_body(t, k):
    """offset of the body `{` of `for pat in EXPR {` / `if let pat = EXPR {` where EXPR starts at k: a block that begins
    EXPR (`in { let v = ..; [v] } {`) is part of the expression, not the body (Codex P2 on #102)"""
    # so is an expression that begins with if / match / unsafe / loop: its blocks are skipped whole, `else` branches
    # included, before the body is looked for (Codex P2 on #102)
    def ws(k):
        while k < len(t) and t[k] in ' \t\n':
            k += 1
        return k
    def skip_block(k):
        depth = 0
        while k < len(t):
            if t[k] == '{': depth += 1
            elif t[k] == '}':
                depth -= 1
                if depth == 0: break
            k += 1
        return ws(k + 1)
    k = ws(k)
    while k < len(t):
        if t[k] == '{':
            k = skip_block(k)
            continue
        km = re.match(r'(?:unsafe|loop|async(?:\s+move)?)\s*(?=\{)', t[k:])
        if km:
            k += km.end()
            continue
        km = re.match(r'(?:if|match|while)\b', t[k:])
        if km:
            b = cond_body(t, k + km.end())
            if b >= len(t) or t[b] != '{':
                break
            k = skip_block(b)
            em = re.match(r'else\b\s*', t[k:])
            if em:
                k += em.end()
            continue
        break
    return item_end(t, k)

def top_level_and(t, a, b):
    """t[a:b] holds `&&` outside every ( ) [ ] { } it opens"""
    depth = 0
    for k in range(a, b):
        ch = t[k]
        if ch in '([{': depth += 1
        elif ch in ')]}': depth = max(0, depth - 1)
        elif depth == 0 and t.startswith('&&', k):
            return True
    return False

def item_shadowed(t, blocks, m, known=frozenset(), lo=-1):
    """a local item `fn name(..)`, `const name: ..` or `static name: ..` binds name in its whole enclosing block, before
    and after it; the body of an impl or trait is no such block (a method or associated const is reached through self
    or Self) (Codex P2 on #102)"""
    # a child module is its own scope: an item or import outside it does not reach a reference inside it
    # (Codex P2 on #102: a root `fn draw` vs `mod unit { use rand::random as draw; .. }`)
    mods = [(a, b) for a, b in module_blocks(t) if a < m.start() < b]
    def reaches(pos):
        # an item or import under a #[cfg(..)] other than cfg(test) may be compiled out (`#[cfg(windows)] fn draw`
        # beside `#[cfg(not(windows))] use rand::random as draw`), so it grants no shadow (Codex P2 on #102)
        am = re.search(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?(?:(?:const|async|unsafe|extern)\s+)*$',
                       t[max(0, pos - 400):pos])
        if am and any(not cfg_true(a)
                      for a in re.findall(r'#\[\s*cfg(?:_attr)?\s*\([^\]]*\]', am.group(1))):
            return False
        if not all(a < pos < b for a, b in mods):
            return False
        # an outer item or import does not reach past a more local RNG import of the same name: a root `fn draw`
        # vs `use rand::random as draw;` inside the test body (Codex P2 on #102)
        a = max(((a, b) for a, b in blocks if a < pos < b), default=(-1, len(t)))[0]
        return a >= rng_lo
    rng_lo = max((a for a, b, ns in imported_unseeded(t) if 0 < a < m.start() < b and m.group(1) in ns), default=-1)
    for fm in re.finditer(r'\b(?:fn|const|static(?:\s+mut)?)\s+' + re.escape(m.group(1)) + r'\b', t):
        a, b = max(((a, b) for a, b in blocks if a < fm.start() < b), default=(-1, len(t)))
        if a >= 0 and re.search(r'\b(?:impl|trait)\b[^;{}]*$', t[max(0, a - 300):a]):
            continue
        if a < m.start() < b and reaches(fm.start()):
            return True
    # a block-local import of something else under the same name (`use crate::fixed::draw;` in a test) shadows the
    # outer RNG import in that block (Codex P2 on #102); a nested rand / fastrand / getrandom import is no shadow
    name = re.escape(m.group(1))
    # known: the RNG names bound in the declaring module or the includer (`use super::draw;` in src/unit.rs re-imports
    # lib.rs's draw) (Codex P2 on #102)
    rng = {n for a, b, ns in imported_unseeded(t) for n in ns if re.fullmatch(r'\w+', n)} | set(known)
    rngq = {n for a, b, ns in imported_unseeded(t) for n in ns if not re.fullmatch(r'\w+', n)} \
        | {n for n in known if not re.fullmatch(r'\w+', n)}
    stmts = use_stmts(t)
    calias = crate_aliases(t, blocks, stmts)
    for pos, st in stmts:
        # `use entropy::random as draw;` through a crate alias in scope is an RNG import, no shadow (Codex P2 on #102)
        if re.search(r'\b(?:rand|fastrand|getrandom)\b', resolve_aliases(pos, st, calias)):
            continue
        # `use super::draw as sample;` or `use super::{draw};` re-imports the outer RNG name: no shadow (C147,
        # Codex P2 on #102)
        if any(re.fullmatch(r'(?:(?:super|crate|self)::)+(\w+)', src) and src.split('::')[-1] in rng
               for src, bound in use_items(st) if bound == m.group(1)):
            continue
        # `use super::entropy::random as draw;` imports an RNG function through an outer crate alias (Codex P2 on #102)
        if any(re.fullmatch(r'(?:(?:super|crate|self)::)+(\w+(?:::\w+)+)', src) and any(
                re.match(q, re.sub(r'^(?:(?:super|crate|self)::)+', '', src) + '()') for q in rngq)
               for src, bound in use_items(st) if bound == m.group(1)):
            continue
        if not re.search(r'(?:::|\{|,|\buse)\s*' + name + r'\s*(?:[,};]|$)|\bas\s+' + name + r'\b', st):
            continue
        inner = [(a, b) for a, b in blocks if a < pos < b]
        if inner and reaches(pos):
            a, b = max(inner)
            if a < m.start() < b:
                return True
        # a file-level explicit import beats a file-level RNG glob of the same name (two explicit imports of one name
        # would not compile) (Codex P2 on #102)
        if not inner and lo == 0 and any(re.search(r'\b(?:rand|fastrand|getrandom)\b', g) and '*' in g
                                         for gp, g in use_stmts(t) if not any(a < gp < b for a, b in blocks)) \
                and not any(src.startswith(('super::', 'self::')) for src, bound in use_items(st) if bound == m.group(1)):
            return True
    return False

def for_pattern_end(t, k):
    """offset of the top-level `in` ending the for-loop pattern that starts at k, or -1: a `;` (at any depth: no
    pattern holds one, an impl body does), an unmatched closing bracket, or `impl .. for Type {` comes first"""
    if re.search(r'\bimpl\b[^;{}]*$', t[max(0, k - 300):k]):
        return -1
    depth = 0
    while k < len(t):
        ch = t[k]
        if ch == ';': return -1
        if ch in '([{': depth += 1
        elif ch in ')]}':
            if depth == 0: return -1
            depth -= 1
        elif depth == 0 and t.startswith('in', k) and not (t[k - 1:k].isalnum() or t[k - 1:k] == '_') \
                and not (t[k + 2:k + 3].isalnum() or t[k + 2:k + 3] == '_'):
            return k
        k += 1
    return -1

def let_pattern_end(t, k):
    """offset of the top-level `=` (not ==, =>, <=, >=, !=) ending the let pattern that starts at k, or -1 when a
    top-level ; or an unmatched closing bracket comes first (a `let` with no initializer)"""
    depth = 0
    while k < len(t):
        ch = t[k]
        if ch in '([{': depth += 1
        elif ch in ')]}':
            if depth == 0: return -1
            depth -= 1
        elif depth == 0 and ch == ';': return -1
        elif depth == 0 and ch == '=' and t[k + 1:k + 2] not in ('=', '>') and t[k - 1:k] not in ('=', '!', '<', '>'):
            return k
        k += 1
    return -1

def arm_shadowed(t, blocks, lo, m):
    """a match arm `pat => ..` binds the names of pat in that arm: its guard `pat if ..`, its { } block, or the
    expression up to the arm's , or the match's closing } (Codex P2 on #102)"""
    if re.match(r'[^;{}]*?=>', t[m.end():]):  # in a guard: the arm's own pattern, before its `if`, binds it
        s = max(t.rfind(c, lo, m.start()) for c in ';{}') + 1
        b = t[s:m.start()]
        k = b.rfind('=>')
        if k >= 0:
            depth, cut = 0, None
            for i in range(k + 2, len(b)):
                if b[i] in '([': depth += 1
                elif b[i] in ')]': depth -= 1
                elif b[i] == ',' and depth == 0: cut = i + 1
            b = b[cut:] if cut is not None else ''
        g = re.search(r'\bif\b', b)
        if g and param_binds(b[:g.start()], m.group(1), typed=False):
            return True
    for am in re.finditer(r'=>', t[lo:m.start()]):
        p, depth, k = lo + am.start(), 0, lo + am.start() - 1
        while k > lo:
            if t[k] in ')]}':
                if depth == 0 and t[k] == '}' and not struct_pattern_close(t, lo, k):
                    break
                depth += 1
            elif t[k] in '([{':
                if depth == 0: break
                depth -= 1
            elif t[k] in ',;' and depth == 0: break
            k -= 1
        pat = re.split(r'\bif\b', t[k + 1:p])[0]  # drop a match guard
        if not param_binds(pat, m.group(1), typed=False):
            continue
        j = p + 2
        while j < len(t) and t[j] in ' \t\n':
            j += 1
        if j < len(t) and t[j] == '{':
            if any(a == j and a < m.start() < b for a, b in blocks):
                return True
            continue
        depth, e = 0, j
        while e < m.start():
            # a turbofish's generic arguments are one unit: pair::<u8, u64>(..) does not end the arm (Codex P2 on #102)
            tf = re.match(r'::\s*<', t[e:e + 40])
            if tf:
                g, e = 1, e + tf.end()
                while e < m.start() and g:
                    if t[e] == '<': g += 1
                    elif t[e] == '>' and t[e - 1] != '-': g -= 1
                    elif t[e] in ';{}': break
                    e += 1
                continue
            if t[e] in '([{': depth += 1
            elif t[e] in ')]}':
                if depth == 0: break
                depth -= 1
            elif t[e] == ',' and depth == 0: break
            e += 1
        if e >= m.start():
            return True
    return False

def struct_pattern_close(t, lo, k):
    """the } at k closes a struct pattern `Path { .. }` (Codex P2 on #102: `Config { draw } =>`), not a block: its
    { follows a path that no keyword (`match x {`, `if c {`) leads"""
    depth, j = 0, k
    while j > lo:
        if t[j] == '}': depth += 1
        elif t[j] == '{':
            depth -= 1
            if depth == 0: break
        j -= 1
    pm = re.search(r'(?:(\w+)\s+)?([A-Za-z_]\w*(?:\s*::\s*\w+)*)\s*$', t[lo:j])
    kw = {'match', 'if', 'while', 'for', 'in', 'return', 'let', 'else', 'loop', 'unsafe', 'move', 'async', 'mut', 'ref'}
    return bool(pm) and pm.group(2).split(':')[0] not in kw and (pm.group(1) or '') not in kw

def arm_pattern(t, lo, m):
    """name sits in a match arm's pattern: not a call, and an `=>` follows at the pattern's own level. The brackets
    it closes on the way (`Some(Config { draw }) =>`) must each open, after the arm began, as a pattern bracket
    (a ( or [, or a { right after a path); a ; on the way, an `=>` before it, or a guard's `if` rules it out
    (Codex P2 on #102)"""
    if m.group(0).rstrip().endswith('(') or '::' in m.group(0):
        return False
    e, depth, up, need = m.end(), 0, 0, 0
    while True:
        if e >= len(t) or t[e] == ';':
            return False
        if depth == 0 and t.startswith('=>', e):
            break
        ch = t[e]
        if ch in '([{': depth += 1
        elif ch in ')]}':
            if depth: depth -= 1
            else: up += 1
        elif ch == ',' and depth == 0:
            need = max(need, up + 1)  # `(draw, b) =>`: a , needs an enclosing pattern bracket
        e += 1
    need = max(need, up)
    k, depth, got = m.start() - 1, 0, 0
    while k >= lo:
        ch = t[k]
        if depth == 0 and ch == '>' and k > 0 and t[k - 1] == '=':
            return False  # in an arm's body
        if ch in ')]}':
            depth += 1
        elif ch in '([{':
            if depth:
                depth -= 1
            elif got < need:
                pv = t[lo:k].rstrip()[-1:]
                if ch == '{' and not (pv.isalnum() or pv == '_'):
                    return False
                got += 1
            else:
                break  # the match's {, or a bracket around the whole match
        elif depth == 0 and got >= need and ch in ',;':
            break
        elif ch == ';':
            return False
        k -= 1
    if got < need:
        return False
    return not re.search(r'\bif\b', t[k + 1:m.start()])  # a guard's `if ..` is an expression (Codex P2 on #102)

def mod_shadowed(t, blocks, m, head, rng=frozenset(), scope=-1):
    """a `mod head { .. }` (not under a #[cfg(..)] other than cfg(test)) declared directly in a block that encloses m,
    and not itself holding m"""
    mods = module_blocks(t)
    def crosses_mod(a, b):
        # a module's items do not reach its child modules: a module between the shadow's block and m ends it
        # (Codex P2 on #102)
        # and a shadow outside the RNG import's own scope (starting at scope) is hidden by that more-local import
        # (Codex P2 on #102)
        return a < scope or any(a < ma and mb <= b and ma < m.start() < mb for ma, mb in mods if (ma, mb) != (a, b))
    # an out-of-line `mod head;` binds the name just as an inline one does (Codex P2 on #102)
    # so does a local type of that name (`struct Rng;` in a test beside `use fastrand::Rng;`) (Codex P2 on #102)
    for fm in re.finditer(r'\bmod\s+' + re.escape(head) + r'\s*[{;]|\b(?:struct|enum|union|type|trait)\s+'
                          + re.escape(head) + r'\b', t):
        # a type alias that names an RNG type is the RNG binding itself (`type Generator = fastrand::Rng;`), no shadow
        if t[fm.start():fm.start() + 4] == 'type' and re.match(
                r'\s*(?:<[^>]*>)?\s*=\s*[^;]*\b(?:fastrand|rand|getrandom|\w*Rng)\b', t[fm.end():]):
            continue
        # so may one that names another alias or an import (`type B = A;` after `type A = Rng;`): erring toward the
        # RNG, it is no shadow (Codex P2 on #102)
        if t[fm.start():fm.start() + 4] == 'type':
            rm = re.match(r'\s*(?:<[^>]*>)?\s*=\s*(?:::\s*)?(\w+)', t[fm.end():])
            if rm and (re.search(r'\btype\s+' + re.escape(rm.group(1)) + r'\b', t)
                       or any(re.search(r'(?:\bas\s+|::\s*|\{\s*|,\s*)' + re.escape(rm.group(1)) + r'\s*[;,}]', st)
                              for _, st in use_stmts(t))):
                continue
        if t[fm.end() - 1] == '{' and any(a == fm.end() - 1 and a < m.start() < b for a, b in blocks):
            continue
        holder = [(a, b) for a, b in blocks if a < fm.start() < b]
        a, b = max(holder) if holder else (-1, len(t))
        if not a < m.start() < b or crosses_mod(a, b):
            continue
        am = re.search(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?$', t[max(0, fm.start() - 400):fm.start()])
        if am and any(not cfg_true(x)
                      for x in re.findall(r'#\[\s*cfg(?:_attr)?\s*\([^\]]*\]', am.group(1))):
            continue
        return True
    # a scoped `use crate::fixed as entropy;` (or `use crate::entropy;`) anywhere in an enclosing block rebinds the leading segment as well, unless it
    # names an RNG crate itself (Codex P2 on #102)
    for at, st in use_stmts(t):
        # rng: names known to be RNG bindings, so `use super::source as entropy;` re-imports and does not shadow
        # `use ::rand as entropy;` names the crate by its absolute path: a re-import, not a shadow (Codex P2 on #102)
        if not any(bound == head and src.lstrip(':').split('::')[0] not in ('rand', 'fastrand', 'getrandom', head)
                   and src.split('::')[-1] not in rng for src, bound in use_items(re.sub(r'\br#(?=\w)', '', st))):
            continue
        holder = [(a, b) for a, b in blocks if a < at < b]
        a, b = max(holder) if holder else (-1, len(t))
        # an import is in scope throughout its block, before its own line too (Codex P2 on #102)
        if not a < m.start() < b or crosses_mod(a, b):
            continue
        am = re.search(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?$', t[max(0, at - 400):at])
        if am and any(not cfg_true(x)
                      for x in re.findall(r'#\[\s*cfg(?:_attr)?\s*\([^\]]*\]', am.group(1))):
            continue
        return True
    return False

def crate_rebound(t, blocks, m, head):
    """an import in this text binding head to an RNG crate (`use ::rand as entropy;`, `use rand;`) in a block that
    encloses m, or at its top level: more local than a module shadow inherited through include! (Codex P2 on #102)"""
    for at, st in use_stmts(t):
        st = re.sub(r'\br#(?=\w)', '', st)
        if not re.search(r'\b(?:use|extern\s+crate)\s+(?:::\s*)?(?:rand|fastrand|getrandom)\s*(?:as\s+' + re.escape(head)
                         + r'\s*)?;', st) or not re.search(r'\b' + re.escape(head) + r'\s*;', st):
            continue
        holder = [(a, b) for a, b in blocks if a < at < b]
        a, b = max(holder) if holder else (-1, len(t))
        if a < m.start() < b:
            return True
    return False

def shadowed(t, blocks, lo, m, known=frozenset()):
    """a complete `let name = ..;` before the reference whose innermost enclosing block still holds the reference,
    or a parameter of an enclosing fn"""
    if param_shadowed(t, blocks, lo, m) or closure_shadowed(t, blocks, lo, m) or pattern_shadowed(t, blocks, lo, m) \
            or arm_shadowed(t, blocks, lo, m) or item_shadowed(t, blocks, m, known, lo):
        return True
    for at, k, ha, hb in let_bindings(t, m.group(1)):
        if at >= m.start():
            break
        if at >= lo and k < m.start() and ha < m.start() < hb:
            return True
    return False

LETS = {}
def let_bindings(t, name):
    """[(let offset, end of its statement)] for each complete `let` in t whose pattern binds name, indexed once per
    text and name so a reference does not rescan every earlier prefix (Codex P2 on #102)"""
    key = (t, name)
    if key in LETS:
        return LETS[key]
    out = []
    for lm in re.finditer(r'\blet\b', t):
        at = lm.start()
        j = at
        while j > 0 and t[j - 1].isspace():
            j -= 1
        if re.search(r'(?:(?<!\w)(?:if|while)|&&)$', t[max(0, j - 6):j]):
            continue  # `if let` / `while let` / `.. && let` bind in their branch only (pattern_shadowed) (Codex P2 on #102)
        # the pattern runs to its top-level `=` (or ;): `let (name,) = ..` and `let S { name, .. } = ..` bind too
        # (Codex P2 on #102)
        depth, e = 0, lm.end()
        while e < len(t):
            c = t[e]
            if c in '([{': depth += 1
            elif c in ')]}': depth -= 1
            elif depth == 0 and (c == ';' or (c == '=' and t[e + 1:e + 2] not in ('=', '>') and t[e - 1] not in '<>!=')):
                break
            e += 1
        if not param_binds(t[lm.end():e], name, typed=False):
            continue
        # a `let` under a #[cfg(..)] other than cfg(test) may be compiled out and shadows nothing (Codex P2 on #102)
        am = re.search(r'((?:#\[[^\]]*\]\s*)+)$', t[max(0, at - 400):at])
        if am and any(not cfg_true(a)
                      for a in re.findall(r'#\[\s*cfg(?:_attr)?\s*\([^\]]*\]', am.group(1))):
            continue
        # the binding exists after its whole statement: the first ; outside ( ) [ ] { } (Codex P2 on #102)
        depth, k = 0, lm.end()
        while k < len(t) and not (depth == 0 and t[k] == ';'):
            if t[k] in '([{': depth += 1
            elif t[k] in ')]}': depth -= 1
            k += 1
        ha, hb = max(((a, b) for a, b in brace_blocks(t) if a < at < b), default=(0, len(t)))
        out.append((at, k, ha, hb))
    LETS[key] = out
    return out

def open_angle(t, pos):
    """the nearest bracket still open before pos is a generic's < (`HashMap<String, u64>`), not ( [ or {"""
    depth, q = 0, pos - 1
    while q >= 0 and pos - q < 400:
        c = t[q]
        if c == '>' and not (q > 0 and t[q - 1] in '-='):
            depth += 1
        elif c in ')]}':
            depth += 1
        elif c == '<':
            if depth == 0:
                return True
            depth -= 1
        elif c in '([{':
            if depth == 0:
                return False
            depth -= 1
        elif c == ';':
            return False
        q -= 1
    return False

def name_pattern(names):
    """an imported unseeded name called (f(), f::<T>()), taken as a value (let g = f; h(f)) (Codex P2 on #102), or a
    renamed unit-struct RNG used as a method receiver (Entropy.next_u64()) (Codex P2 on #102), or a value before a
    closing ] or } (`[draw]`, `{ draw }`) (Codex P2 on #102), or cast (`draw as fn() -> u64`) (Codex P2 on #102); a
    turbofish may nest generics (`draw::<Option<u64>>()`) (Codex P2 on #102), or a renamed unit struct built with braces
    (`Entropy {}.next_u64()`, `let r = Entropy {};`) (Codex P2 on #102)"""
    return re.compile(r'(?<![\w.:])(' + '|'.join(sorted(names)) + r')(?:\s*::\s*<(?:[^<>]|<(?:[^<>]|<[^<>]*>)*>)*>)?(?:\s*\(|(?=\s*(?:[;,)\]}]|\.(?!\.))|\s+as\b|\s*\{\s*\}\s*[;,.)\]]))')

def alias_decls(t, site=None):
    """the crate-alias declarations of t (`use rand as entropy;`, `extern crate rand as entropy;`) visible at site, as
    text: those in a block that encloses site inside its innermost module (Codex P2 on #102), or at the top level when
    site is None. A compiled-out declaration is left out, since the copy loses its attributes (Codex P2 on #102)."""
    blocks = brace_blocks(t)
    if site is None:
        visible = lambda pos: not any(a < pos < b for a, b in blocks)
    else:
        mods = [(a, b) for a, b in module_blocks(t) if a < site < b]
        floor = max(mods)[0] if mods else -1
        def visible(pos):
            holder = [(a, b) for a, b in blocks if a < pos < b]
            if not holder:
                return floor < 0
            a, b = max(holder)
            return a < site < b and a >= floor
    return '\n'.join([st for pos, st in use_stmts(t) if visible(pos) and not cfg_off(t, pos)
                      and re.search(r'\b(?:rand|fastrand|getrandom)\b', st) and re.search(r'\bas\s+\w+', st)]
                     + [m.group(0) for m in re.finditer(r'\bextern\s+crate\s+(?:rand|fastrand|getrandom)\s+as\s+\w+\s*;', t)
                        if visible(m.start()) and not cfg_off(t, m.start())])

def nested_decls(path, t, seen=None):
    """alias_decls(t) of an included file and, transitively, of the files it includes at its top level, which share
    its scope (`outer.inc` including `alias.inc`) (Codex P2 on #102)"""
    seen = set() if seen is None else seen
    if path in seen:
        return ''
    seen.add(path)
    out = [alias_decls(t)]
    blocks = brace_blocks(t)
    try:
        src = open(path, encoding='utf-8', errors='replace').read()
    except OSError:
        src = ''
    for m in INCLUDE.finditer(src):
        if t[m.start():m.start() + 7] != 'include' or any(a < m.start() < b for a, b in blocks) \
                or any(a <= m.start() < b for a, b in off_spans(t)):
            continue
        c = os.path.normpath(os.path.join(os.path.dirname(path), inc_path(m)))
        try:
            out.append(nested_decls(c, mask(open(c, encoding='utf-8', errors='replace').read()), seen))
        except OSError:
            pass
    return '\n'.join(x for x in out if x)

def shared_imports(path, t, seen=None, decls=''):
    """unseeded names imported at the top level of an included file, through nested top-level include!s; decls are
    the includer's top-level crate aliases, which the shared scope gives the included file too (`use rand as entropy;`
    beside `include!("x.inc")`, whose `use entropy::random as draw;` binds the RNG) (Codex P2 on #102)"""
    seen = set() if seen is None else seen
    if path in seen:
        return set()
    seen.add(path)
    decls = '\n'.join(x for x in (decls, alias_decls(t)) if x)
    tt = t + '\n' + decls if decls else t
    got = set().union(*[ns for a, b, ns in imported_unseeded(tt) if (a, b) == (0, len(tt))] or [set()])
    blocks = brace_blocks(t)
    try:
        src = open(path, encoding='utf-8', errors='replace').read()  # the include path is masked in t
    except OSError:
        return got
    for m in INCLUDE.finditer(src):
        # a compiled-out `#[cfg(not(test))] include!(..)` shares nothing (Codex P2 on #102)
        if t[m.start():m.start() + 7] != 'include' or any(a < m.start() < b for a, b in blocks) \
                or any(a <= m.start() < b for a, b in off_spans(t)):
            continue
        c = os.path.normpath(os.path.join(os.path.dirname(path), inc_path(m)))
        try:
            got |= shared_imports(c, mask(open(c, encoding='utf-8', errors='replace').read()), seen, decls)
        except OSError:
            pass
    return got

def memo_text(f, copy):
    """f(t) memoized by text: these helpers are pure in t, and a reference check would otherwise recompute them for
    every candidate (quadratic in the test file) (Codex P2 on #102); copy keeps the cached value unshared"""
    cache = {}
    def g(t):
        if t not in cache:
            cache[t] = f(t)
        return copy(cache[t])
    return g
module_blocks = memo_text(module_blocks, list)
brace_blocks = memo_text(brace_blocks, list)
use_stmts = memo_text(use_stmts, list)
imported_unseeded = memo_text(imported_unseeded, lambda v: [(a, b, set(ns)) for a, b, ns in v])
_crate_aliases = crate_aliases
ALIASES = {}
def crate_aliases(t, blocks, stmts):
    """memoized by text: blocks and stmts are always brace_blocks(t) and use_stmts(t) (Codex P2 on #102)"""
    if t not in ALIASES:
        ALIASES[t] = _crate_aliases(t, blocks, stmts)
    return list(ALIASES[t])

hits, done = [], set()
def super_imports(t, parent, lo=0, hi=None, ancestors=()):
    """names of the parent module (bound to unseeded RNG functions) that the module spanning t[lo:hi] imports with
    use super::..: the glob takes all of them; an explicit name or `name as alias` takes that one (Codex P2 on #102).
    A `use super::` inside a module nested in that span belongs to the nested module and is skipped. Returns
    [(scope start, scope end, names)]: a use inside a fn body or inner block reaches only that block."""
    hi = len(t) if hi is None else hi
    nested = [(a, b) for a, b in module_blocks(t) if lo <= a and b <= hi and (a, b) != (lo, hi)]
    own = t.find('{', lo) if (lo, hi) in module_blocks(t) else -1  # an inline module's own body brace, not a fn's
    inner = [(a, b) for a, b in brace_blocks(t) if lo <= a and b <= hi
             and not any(na <= a < nb for na, nb in nested) and a != own]
    scoped = []
    # through use_stmts, so a leading group `use {super::draw as sample};` is read like `use super::draw as sample;`
    # (Codex P2 on #102)
    # every `use super::..` is flattened item by item, globs included, so a nested group
    # `use super::{super::draw as sample};` or `use super::{super::*};` is read like `use super::super::draw as sample;`
    # or `use super::super::*;` before its depth is counted (Codex P2 on #102)
    sups = [(p, src[len('super::'):] + ('' if bound == '*' else ' as ' + bound)) for p, st in use_stmts(t)
            if lo <= p < hi and re.search(r'\buse\s+super\b', st)
            for src, bound in use_items(re.sub(r'\br#(?=\w)', '', st), globs=True) if src.startswith('super::')]
    # `use super::super::draw as sample;` names the grandparent's binding: ancestors are the names bound in the
    # parent's parent and up, as far as they are known (Codex P2 on #102)
    chain = [parent] + list(ancestors)
    for at, sbody in sups:
        if any(a <= at < b for a, b in nested):
            continue
        out = set()
        body = re.sub(r'\br#(?=\w)', '', sbody)  # `use super::draw as r#gen;` binds gen (Codex P2 on #102)
        up = 0
        while re.match(r'\s*super\s*::', body):
            body, up = re.sub(r'^\s*super\s*::\s*', '', body), up + 1
        if up >= len(chain):
            continue
        parent = chain[up]
        crates = {}
        for n in parent:
            cm = re.fullmatch(r'(\w+)(\\s\*::.*)', n, re.S)
            if cm:
                crates.setdefault(cm.group(1), []).append(cm.group(2))
        if re.search(r'(^|[{,\s])\*', body):
            out |= set(parent)
        for nm in (n for n in parent if re.fullmatch(r'\w+', n)):
            if re.search(r'(^|[{,\s])' + nm + r'\s*(?:[},]|$)', body):
                out.add(nm)
        for nm, alias in re.findall(r'\b(\w+)\s+as\s+(\w+)', body):
            if nm in parent:
                out.add(alias)
        # a renamed crate of the parent (`use rand as src;`) is stored as its qualified pattern `src\s*::\s*(..)`;
        # re-importing it (`use super::src;`, `use super::src as e;`) carries the pattern under the new name
        # (Codex P2 on #102)
        for head, tail in crates.items():
            if re.search(r'(^|[{,\s])' + head + r'\s*(?:[},]|$)', body):
                out |= {head + tl for tl in tail}
            for alias in re.findall(r'\b' + head + r'\s+as\s+(\w+)', body):
                out |= {alias + tl for tl in tail}
            # an item imported through the parent's crate alias (`use super::entropy::random as draw;`) binds the
            # RNG function itself when the alias pattern covers its path (Codex P2 on #102)
            im = re.fullmatch(r'\s*' + head + r'\s*::\s*((?:\w+\s*::\s*)*\w+)(?:\s+as\s+(\w+))?\s*', body)
            if im and im.group(2) != '_' and any(re.match(head + tl, head + '::' + re.sub(r'\s+', '', im.group(1)) + '()')
                                                 for tl in tail):
                out.add(im.group(2) or re.split(r'\s*::\s*', im.group(1))[-1])
        if out:
            holder = [(a, b) for a, b in inner if a < at < b]
            a, b = max(holder) if holder else (lo, hi)
            scoped.append((a, b, out))
    return scoped

def module_names(t, imports, site):
    """unseeded names bound at module level in the module that encloses site (not in its ancestors, not fn-local)"""
    holder = [(a, b) for a, b in module_blocks(t) if a < site < b]
    if holder:
        ma, mb = max(holder)
        own = {(ma, mb), (t.index('{', ma), mb)}
    else:
        own = {(0, len(t))}
    names = set()
    for a, b, ns in imports:
        if (a, b) in own:
            names |= ns
    # a module-level `fn draw()` (or const / static) of the module itself shadows a glob-imported draw: a child's
    # `use super::*` then reaches the local item, not the RNG import (Codex P2 on #102)
    body = max(own, key=lambda x: x[0])
    blocks = brace_blocks(t)
    def local_item(n):
        for im in re.finditer(r'\b(?:fn|const|static)\s+' + re.escape(n) + r'\b', t[body[0]:body[1]]):
            at = body[0] + im.start()
            inner = [(a, b) for a, b in blocks if a < at < b]
            if (max(inner) if inner else (0, len(t)))[0] in (body[0], ) or (not inner and body == (0, len(t))):
                # a shadow under a cfg that may be off (`#[cfg(feature = "x")] fn random()`) may not exist: it removes
                # no binding (Codex P2 on #102)
                am = re.search(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?(?:(?:const|async|unsafe|extern)\s+)*$',
                               t[max(0, at - 400):at])
                if am and any(not cfg_true(x) for x in re.findall(r'#\[\s*cfg(?:_attr)?\s*\([^\]]*\]', am.group(1))):
                    continue
                if not any(a <= at < b for a, b in off_spans(t)):
                    return True
        return False
    names = {n for n in names if not (re.fullmatch(r'\w+', n) and local_item(n))}
    return frozenset(names)  # plain names and crate-alias patterns (`r\s*::\s*(..)`), which a `use super::*` takes

def names_at(imports, site):
    names = set()
    for a, b, ns in imports:
        if a <= site < b:
            names |= ns
    return frozenset(n for n in names if re.fullmatch(r'\w+', n))  # plain names (not crate-alias patterns)

def scan(path, whole, inherited=frozenset(), parent=frozenset(), ancestors=(), xprelude=frozenset(),
         modshadow=frozenset(), beside=None):
    """inherited: unseeded names imported where this file was include!d (include! keeps the includer's scope);
    parent: unseeded names bound in the declaring module, reachable through use super::; ancestors: the names bound
    in the declaring module's parent and up, reachable through use super::super:: (Codex P2 on #102)"""
    path = os.path.normpath(path)
    # the module directory is part of the key: a file scanned by the directory walk before its #[path] declaration
    # was seen resolves its `mod x;` children elsewhere, so it is scanned again once that is known (Codex P2 on #102)
    mdir = module_dir(path, beside)
    ancestors = tuple(ancestors)
    key = (whole, inherited, parent, mdir, ancestors, xprelude, modshadow)
    if (path, key) in done or (path, (True, inherited, parent, mdir, ancestors, xprelude, modshadow)) in done:
        return
    done.add((path, key))
    try:
        src = open(path, encoding='utf-8', errors='replace').read()
    except OSError:
        return
    # a raw identifier is the bare name to every pattern: rand::r#random() is rand::random() (Codex P2 on #102);
    # `r#` becomes two blanks so offsets stay put (raw strings are already masked)
    t = norm(src)
    # test_spans also covers a test-marked out-of-line `mod x;` (the item ends at its ;)
    spans = [(0, len(t))] if whole else test_spans(t)
    # an inner #![cfg(test)] makes its whole file, or its inline module, test code (Codex P2 on #102)
    for im in re.finditer(r'#!\[', t):
        if not is_test_attr('#' + t[im.start() + 2:attr_end(t, im.start())]):
            continue
        # the innermost enclosing block: a module, or a fn body whose item alone is test code (Codex P2 on #102)
        holder = [(a, b) for a, b in brace_blocks(t) if a < im.start() < b]
        if holder:
            spans.append(max(holder))
        else:
            whole, spans = True, [(0, len(t))]
    imports = imported_unseeded(t) + ([(0, len(t), set(inherited))] if inherited else [])
    # super::name(): a name the parent module binds to an unseeded RNG (Codex P2 on #102)
    supq = [(0, len(t), set(parent), 1)] if parent else []
    # super::super::draw() names an ancestor's binding directly (Codex P2 on #102)
    supq += [(0, len(t), set(ns), d + 2) for d, ns in enumerate(ancestors) if ns]
    # include! shares one scope both ways: unseeded names an included file imports apply here too (Codex P2 on #102)
    kids = []
    for child, _, site in include_children(path, src, t, spans, whole):
        try:
            kids.append((child, site, norm(open(child, encoding='utf-8', errors='replace').read())))
        except OSError:
            continue
    # sibling includes in one block share its scope: a crate alias one of them declares reaches the others' imports
    # (`include!("alias.inc"); include!("imports.inc");`) (Codex P2 on #102)
    def site_block(site):
        holder = [(a, b) for a, b in brace_blocks(t) if a < site < b]
        return max(holder) if holder else (0, len(t))
    for child, site, ct in kids:
        sib = [nested_decls(oc, ot) for oc, os_, ot in kids if oc != child and site_block(os_) == site_block(site)]
        # only the included file's top-level imports reach the shared scope; a nested `mod m { use .. }` keeps its own.
        # Includes chain: a file included at the top level of an included file shares the same scope
        got = shared_imports(child, ct, decls='\n'.join(x for x in [alias_decls(t, site)] + sib if x))
        if got:  # they reach the include site's innermost block (a module, a fn body, an inner block) (Codex P2 on #102)
            blocks = [(a, b) for a, b in brace_blocks(t) if a < site < b]
            a, b = max(blocks) if blocks else (0, len(t))
            imports.append((a, b, got))
        # the reverse: a crate alias the included file declares (`use rand as entropy;` in alias.inc) reaches the
        # includer's own imports (`use entropy::random as draw;`) in the include site's block. The included
        # declarations are spliced in at the end of that block and the includer's imports classified again, their
        # offsets mapped back (Codex P2 on #102)
        cd = nested_decls(child, ct)
        if cd:
            holder = [(a, b) for a, b in brace_blocks(t) if a < site < b]
            ins = max(holder)[1] - 1 if holder else len(t)
            extra = '\n' + cd + '\n'
            back = lambda x: x if x <= ins else x - len(extra)
            imports.extend((back(a), back(b), ns) for a, b, ns in imported_unseeded(t[:ins] + extra + t[ins:]))
    imports.extend(super_imports(t, parent, ancestors=ancestors))
    def up_chain(cur):
        """the names bound in each module enclosing offset cur, innermost first, then this file's parent and up"""
        ups = []
        while True:
            holder = [(ma, mb) for ma, mb in module_blocks(t) if ma < cur < mb]
            if not holder:
                return ups + [parent] + list(ancestors)
            cur = max(holder)[0]
            ups.append(module_names(t, imports, cur))
    # an inline `mod m { use super::x as y; }` resolves against the names bound around it, outermost first
    for a, b in sorted(module_blocks(t)):
        outer = module_names(t, imports, a)
        imports.extend(super_imports(t, outer, a, b, up_chain(a)))
        if outer:
            supq.append((a, b, set(outer), 1))
        supq.extend((a, b, set(ns), d + 2) for d, ns in enumerate(up_chain(a)) if ns)
    # `extern crate rand as entropy;` at a file's top level puts entropy in the extern prelude: every module below
    # reaches it without a use, in this file and in its `mod x;` files (Codex P2 on #102)
    top = brace_blocks(t)
    ext = {am.group(1) for p, st in use_stmts(t) if not any(a < p < b for a, b in top)
           for am in [re.search(r'\bextern\s+crate\s+(?:rand|fastrand|getrandom)\s+as\s+(\w+)',
                                re.sub(r'\br#(?=\w)', '', st))] if am}
    xprelude = frozenset(xprelude) | {n for a, b, ns in imports if (a, b) == (0, len(t)) for n in ns
                                      if any(n.startswith(x + r'\s*::') for x in ext)}
    prelude_k = 0
    if xprelude:
        # `::entropy::random()` names the extern-prelude alias by its absolute path (Codex P2 on #102)
        imports.append((0, len(t), set(xprelude) | {r'::\s*' + n for n in xprelude if not n.startswith('::')}))
        prelude_k = len(imports)
    rng_heads = {re.match(r'\w*', n).group(0) for _, _, names in imports + [x[:3] for x in supq] for n in names} - {''}
    pats = [(UNSEEDED, 0, len(t))] + [(name_pattern(names), a, b) for a, b, names in imports] \
        + [(re.compile(r'(?<![\w:])' + r'super\s*::\s*' * depth + name_pattern(names).pattern[len(r'(?<![\w.:])'):]), a, b)
           for a, b, names, depth in supq]
    # imports are not draws; `impl Fn() + use<>` is a precise capture bound, not an import (Codex P2 on #102)
    uses = [(u.start(), u.end()) for u in re.finditer(r'\b(?:use(?!\s*<)|extern\s+crate)\b[^;]*;', t)]
    seen, mods, blocks = set(), module_blocks(t), brace_blocks(t)
    # an item or statement compiled out of the test build (`#[cfg(not(test))] fn prod() { rand::random() }`) draws
    # nothing there, even inside a whole test file (Codex P2 on #102)
    offs = off_spans(t)
    def fast_seeded(m):
        """`fastrand::seed(7);` earlier in the same fn body seeds the thread-local generator its later draws (and
        `fastrand::Rng::new()`) take from: those are reproducible (Codex P2 on #102)"""
        # only a call runs here: a function value (`thread::spawn(fastrand::Rng::new)`) runs wherever it is passed
        # (Codex P2 on #102)
        # `let r: fastrand::Rng = Default::default();` calls the default constructor too (Codex P2 on #102)
        if not (m.group(0).rstrip().endswith('(') or re.match(r'[\w\s:]*(?:<[^<>]*>\s*)?\(', t[m.end():])
                # a wrapped initializer too (`= { Default::default() }`) (Codex P2 on #102)
                or re.match(r'[\w\s:]*=\s*(?:[({]\s*)*(?:(?:std|core)\s*::\s*default\s*::\s*)?Default\s*::\s*default\s*\(',
                            t[m.end():])):
            return False
        fns = [(a, b) for a, b in blocks if a < m.start() < b and re.search(r'\bfn\b[^{};]*$', t[max(0, a - 300):a])]
        if not fns:
            return False
        a = max(fns)[0]
        # the seed must run before the draw: a statement of its own directly in the fn body, not inside an inner block
        # (`if false { fastrand::seed(7); }`) or a closure (Codex P2 on #102)
        # the draw call's end: its arguments run before it draws
        call_end, op = m.end(), re.search(r'\(', t[m.start():m.end() + 200])
        if op:
            depth, q = 0, m.start() + op.start()
            while q < len(t):
                if t[q] in '([{':
                    depth += 1
                elif t[q] in ')]}':
                    depth -= 1
                    if depth == 0:
                        break
                q += 1
            call_end = q
        def runs(sm):
            at = a + sm.start()
            # the seed call completes before the draw: `fastrand::seed(fastrand::u64(..))` draws its own argument
            # first, unseeded (Codex P2 on #102)
            depth, j = 0, a + sm.end() - 1
            while j < len(t):
                if t[j] in '([{':
                    depth += 1
                elif t[j] in ')]}':
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            if j >= m.start():
                return False
            # an .await between seed and draw may resume the future on another thread (Codex P2 on #102), and so may
            # one in the draw's own arguments, evaluated before it (`fastrand::u64({ x.await; 0..9 })`)
            if re.search(r'\.\s*await\b', t[j:call_end]):
                return False
            nm = re.escape(sm.group(2))
            # a qualified `fastrand::seed` names a local `mod fastrand` when one exists; `::fastrand::seed` the crate
            # (Codex P2 on #102)
            # so does one that a `use fixed as fastrand;` rebinds (Codex P2 on #102)
            if sm.group(1) and re.match(r'fastrand\b', sm.group(1).lstrip()) and (
                    re.search(r'\bmod\s+fastrand\b', t) or re.search(r'\bas\s+fastrand\b', t)):
                return False
            # a bare seed(..) that a local binding shadows (`let seed = |_: u64| ();`, a nested `fn seed`, a parameter)
            # is not fastrand's (Codex P2 on #102)
            # so may any `fn seed` of the file, in this module or another (Codex P2 on #102): erring toward the flag
            if not sm.group(1) and (re.search(r'\b(?:let\s+(?:mut\s+)?|fn\s+)' + nm + r'\b', t[a:at])
                                    or re.search(r'\bfn\s+' + nm + r'\b', t)
                                    # a use from elsewhere binding the same name, in any module (`use std::mem::drop
                                    # as init;` beside `mod helper { use fastrand::seed as init; }`) (Codex P2 on #102)
                                    or any(not re.search(r'\bfastrand\b', st) and re.search(
                                        r'\bas\s+' + nm + r'\b|(?:::|\{|,)\s*' + nm + r'\s*[;,}]', st)
                                        for _, st in use_stmts(t))
                                    or re.search(r'\b' + nm + r'\s*:', t[max(0, a - 300):a])
                                    or re.search(r'\|[^|]*\b' + nm + r'\b[^|]*\|', t[a:at])):
                return False
            # a seed in an inner block counts when that block also holds the draw, after it (`for _ in 0..2 {
            # fastrand::seed(7); fastrand::u64(..); }`) (Codex P2 on #102); one in a sibling block does not
            inner = max(((ba, bb) for ba, bb in blocks if a <= ba < at < bb), default=None)
            # outer attributes may stand before the seed statement (`#[allow(unused)] fastrand::seed(7);`); a cfg among
            # them may remove it, so it does not count then (Codex P2 on #102)
            attrs = re.search(r'(?:#\[[^\]]*\]\s*)*$', t[max(0, at - 400):at])
            if re.search(r'#\[\s*cfg', attrs.group(0)):
                return False
            return inner is not None and inner[0] < m.start() < inner[1] \
                and re.search(r'[;{}]\s*$', t[:at - len(attrs.group(0))]) is not None
        # the draw must run on the seeding thread: one inside a closure (`thread::spawn(|| fastrand::u64(..))`) may run
        # anywhere, so it keeps no exemption (Codex P2 on #102)
        # so may an async block's, moved to a runtime's worker (`tokio::spawn(async { fastrand::u64(..) })`)
        lo = a
        for cm in re.finditer(r'(?:(?<=[(,=;{&])|(?<=\bmove)|(?<=\breturn)|(?<=\basync)|(?<=&mut))\s*(?:move\s*)?\|(?:[^|;{}()\[\]]|\[[^\]|]*\]|\([^)|]*\)|\{[^{}|]*\})*\|'
                              r'|\basync\s*(?:move\s*)?(?=\{)', t[a:m.start()]):
            e = a + cm.end()
            nb = re.match(r'\s*\{', t[e:])
            if nb:
                end = dict(blocks).get(e + nb.end() - 1, len(t))
            else:
                depth, end = 0, e
                while end < len(t):
                    c = t[end]
                    if c in '([{':
                        depth += 1
                    elif c in ')]}':
                        if depth == 0:
                            break
                        depth -= 1
                    elif c in ',;' and depth == 0:
                        break
                    end += 1
            # a seed in the same closure, before the draw, runs on the same thread: only seeds inside the innermost
            # enclosing closure count (Codex P2 on #102)
            if m.start() < end:
                lo = max(lo, e)
        def fast_src(name):
            """the fastrand items that name is bound to here (`use fastrand::{u64 as draw};` binds draw to u64); none
            when rand or getrandom binds it too (`use rand::fill;` is rand's unseeded fill) (Codex P2 on #102)"""
            srcs, other = set(), False
            for _, st in use_stmts(t):
                um = re.search(r'\buse\s+(?:::\s*)?(rand|fastrand|getrandom)\b(.*)', st, re.S)
                if not um:
                    continue
                body, got = um.group(2), set()
                for am in re.finditer(r'(\w+)\s+as\s+' + re.escape(name) + r'\b', body):
                    got.add(am.group(1))
                # `use fastrand::seed;` binds seed too: the body is `::seed` (Codex P2 on #102); a path segment
                # (`seed::x`) binds nothing
                for pm in re.finditer(r'(?<!\w)(?:' + re.escape(name) + r'|\*)(?!\w)(?!\s*::)', body):
                    if not re.search(r'\bas\s*$', body[:pm.start()]) and not re.match(r'\s+as\b', body[pm.end():]):
                        got.add(name)
                if got:
                    if um.group(1) == 'fastrand':
                        srcs |= got
                    else:
                        other = True
            return set() if other else srcs
        def fast_rng_name(name, depth=0):
            """whether name is fastrand's Rng: imported as it, or a type alias of it, directly or through other aliases
            (`use fastrand::Rng; type Generator = Rng;`) (Codex P2 on #102)"""
            if 'Rng' in fast_src(name):
                return True
            tm = re.search(r'\btype\s+' + re.escape(name) + r'\s*=\s*((?:::\s*)?(?:\w+\s*::\s*)*\w+)\s*;', t)
            if not tm or depth > 8:
                return False
            rhs = re.sub(r'\s+', '', tm.group(1)).lstrip(':')
            if re.fullmatch(r'(?:' + heads + r')::Rng', rhs):
                return True
            return re.fullmatch(r'\w+', rhs) is not None and rhs != name and fast_rng_name(rhs, depth + 1)
        # fastrand's seed under any bound name: `use fastrand::{seed as init};` binds init (Codex P2 on #102)
        seeders = {'seed'} | {sa.group(1) for _, st in use_stmts(t) if re.search(r'\bfastrand\b', st)
                              for sa in re.finditer(r'\bseed\s+as\s+(\w+)', st)}
        # the crate under an alias (`use fastrand as f;`): f::seed seeds, f::u64 draws (Codex P2 on #102)
        # an alias that the file also binds otherwise (`mod f {..}` in a sibling module, another `use x as f;`, an
        # item named f) may name that instead where the seed is called: it does not count (Codex P2 on #102)
        fal = re.findall(r'\b(?:use\s+(?:::\s*)?fastrand|extern\s+crate\s+fastrand)\s+as\s+(\w+)\s*;', t)
        heads = '|'.join(['fastrand'] + sorted(
            al for al in set(fal)
            if not re.search(r'\b(?:mod|fn|struct|enum|union|trait|type|const|static)\s+' + re.escape(al) + r'\b', t)
            and len(re.findall(r'\bas\s+' + re.escape(al) + r'\b', t)) == fal.count(al)
            and not re.search(r'\buse\s[^;]*(?:::|\{|,)\s*' + re.escape(al) + r'\s*[;,}]', t)))
        return any(a + sm.start() >= lo and runs(sm) and (sm.group(2) == 'seed' if sm.group(1) else 'seed' in fast_src(sm.group(2)))
                   for sm in re.finditer(r'(?<![\w:])((?:::\s*)?(?:' + heads + r')\s*::\s*)?(' + '|'.join(map(re.escape, sorted(seeders)))
                                         + r')\s*\(', t[a:m.start()])) and (
            re.match(r'(?:::\s*)?(?:' + heads + r')\s*::', m.group(0)) is not None
            or re.fullmatch(r'\w+', m.group(1) or '') is not None
            and any(x in ENTROPY_GLOB['fastrand'] for x in fast_src(m.group(1)))
            # an imported `fastrand::Rng` (`use fastrand::Rng as Generator;`): Generator::new() forks the same seeded
            # generator as fastrand::Rng::new() (Codex P2 on #102)
            or re.match(r'\w+(?:\s*::\s*(?:new|default)\b|(?!\s*::))', m.group(0)) is not None
            and fast_rng_name(re.match(r'\w+', m.group(0)).group(0)))
    for k, (pat, lo, hi) in enumerate(pats):
        # a binding from a use does not reach into a child module's body (only through that module's own use super::),
        # and super:: inside a child module means that child's parent, not this one
        below = [(a, b) for a, b in mods if lo <= a and b <= hi and (a, b) != (lo, hi)] if k > 0 and k != prelude_k \
            else []
        for m in pat.finditer(t, lo, hi):
            # `fixed::rand::random()` names a module's item, not the crate: only crate::, self:: or super:: (or a
            # leading ::) may stand before a crate path (Codex P2 on #102)
            qm = re.search(r'(\w+)\s*::\s*$', t[max(0, m.start() - 64):m.start()])
            if qm and qm.group(1) not in ('crate', 'self', 'super') \
                    and re.match(r'(?:rand|fastrand|getrandom)\b', m.group(0)):
                continue
            # `Fixed::thread_rng()` is a type's own associated function: a bare built-in name of the global pattern
            # behind a CamelCase qualifier that is no RNG type or trait names nothing of rand (Codex P2 on #102)
            # only rand's free functions are skipped this way: an entropy constructor behind a renamed RNG type
            # (`Generator::from_os_rng()` for `StdRng as Generator`) stays a draw (Codex P2 on #102)
            if k == 0 and qm and re.match(r'[A-Z]', qm.group(1)) \
                    and re.match(r'(?:thread_rng|rng|random|random_range|random_bool|random_ratio|random_iter|fill)\b',
                                 m.group(0)) \
                    and qm.group(1) not in ('Rng', 'RngCore', 'TryRngCore', 'CryptoRng', 'SeedableRng', 'ThreadRng',
                                            'OsRng', 'StdRng', 'SmallRng', 'Distribution', 'StandardUniform',
                                            'Standard', 'Uniform', 'Alphanumeric', 'SliceRandom', 'IteratorRandom',
                                            'IndexedRandom', 'Rand', 'Self', 'Default'):
                continue
            # `Fixed::from_entropy()` of a type the file defines itself, that implements no SeedableRng and that no use
            # rebinds, is that type's own function (Codex P2 on #102)
            if k == 0 and qm and re.match(r'[A-Z]', qm.group(1)) \
                    and re.match(r'(?:try_)?(?:from_entropy|from_os_rng)\b', m.group(0)) \
                    and re.search(r'\b(?:struct|enum|union)\s+' + re.escape(qm.group(1)) + r'\b', t) \
                    and not re.search(r'\bSeedableRng\b[^;{}]*\bfor\s+' + re.escape(qm.group(1)) + r'\b', t) \
                    and not re.search(r'\bas\s+' + re.escape(qm.group(1)) + r'\b', t):
                continue
            # `mock::thread_rng()` behind a local `mod mock` that no use rebinds names that module's own function
            # (Codex P2 on #102)
            if k == 0 and qm and re.match(r'[a-z_]', qm.group(1)) \
                    and qm.group(1) not in ('crate', 'self', 'super', 'rand', 'fastrand', 'getrandom') \
                    and not re.match(r'(?:rand|fastrand|getrandom)\b', m.group(0)) \
                    and re.search(r'\bmod\s+' + re.escape(qm.group(1)) + r'\s*[{;]', t) \
                    and not re.search(r'\buse\s[^;]*(?:::|\{|,|\bas)\s*' + re.escape(qm.group(1)) + r'\s*[;,}]', t):
                continue
            # an imported name that is also a primitive type (`use fastrand::*;` brings u64, bool, char ..) in a type
            # position (`n as u64`, `x: u64`, `-> u64`, `Vec<u64>`, `&u64`, `[u64; 4]`) names the type, which Rust
            # resolves in the type namespace, not the RNG function (Codex P2 on #102)
            if k > 0 and re.fullmatch(r'(?:u8|u16|u32|u64|u128|usize|i8|i16|i32|i64|i128|isize|f32|f64|bool|char|str)',
                                      m.group(1) or '') and not m.group(0).rstrip().endswith('(') \
                    and (re.search(r'(?:\bas|(?<!:):|->|<|&(?:\s*mut\b)?|\*\s*(?:const|mut)\b)\s*$',
                                   t[max(0, m.start() - 16):m.start()])
                         or re.search(r',\s*$', t[max(0, m.start() - 16):m.start()]) and open_angle(t, m.start())
                         or re.search(r'\[\s*$', t[max(0, m.start() - 4):m.start()]) and re.match(r'\s*;', t[m.end():])):
                continue
            # `crate::rand::random()` names the crate root's own `mod rand` when there is one, compiled in for tests
            # (Codex P2 on #102)
            rm = re.match(r'(rand|fastrand|getrandom)\b', m.group(0))
            if qm and qm.group(1) == 'crate' and rm and any(
                    not any(a < fm.start() < b for a, b in blocks) and not cfg_off(t, fm.start())
                    and all(cfg_true(x) for x in re.findall(r'#\[\s*cfg(?:_attr)?\s*\([^\]]*\]',
                                                           (re.search(r'((?:#\[[^\]]*\]\s*)*)(?:pub(?:\s*\([^)]*\))?\s+)?$',
                                                                      t[max(0, fm.start() - 400):fm.start()]).group(1))))
                    for fm in re.finditer(r'\bmod\s+' + rm.group(1) + r'\s*[{;]', t)):
                continue
            if any(a <= m.start() < b for a, b in offs) or fast_seeded(m):
                continue
            if m.start() in seen or not any(a <= m.start() < b for a, b in spans) \
                    or any(a <= m.start() < b for a, b in uses) or any(a <= m.start() < b for a, b in below):
                continue
            # an imported name shadowed by a whole `let name = ..;` earlier in an enclosing block is a local value; the
            # binding exists only after its statement, so `let mut rng = rng();` still calls the import (Codex P2 on #102)
            # The let's own block must still be open at the call: a binding inside an inner { } that has closed no
            # longer shadows (Codex P2 on #102)
            # (only for unqualified names: a local cannot shadow super::name(), the supq patterns after the imports)
            # bare built-in names of the global pattern (thread_rng, OsRng) are shadowed the same way (Codex P2 on #102)
            # a qualified reference (`rand::thread_rng()`) names the crate's item whatever local shares its last
            # segment (Codex P2 on #102)
            if k <= len(imports) and re.fullmatch(r'\w+', m.group(1) or '') \
                    and not re.search(r'::\s*$', t[max(0, m.start() - 16):m.start()]) \
                    and shadowed(t, blocks, lo, m, set(parent) | set(inherited)):
                continue
            # a renamed crate's path `entropy::random()` resolves to a local `mod entropy { .. }` declared in an
            # enclosing block, which shadows the crate alias there (Codex P2 on #102)
            hm = re.match(r'(\w+)\s*::', m.group(1) or '')
            # a local `mod rand { .. }` in scope also shadows the crate behind a built-in `rand::random()` path
            # (Codex P2 on #102); `::rand::..` names the extern crate and is not shadowed
            if hm and (0 < k <= len(imports) or k == 0 and hm.group(1) in ('rand', 'getrandom', 'fastrand')
                       # `self::rand::` / `super::` / `crate::` is a local path; only a leading `::` is the crate
                       # (Codex P2 on #102)
                       and not re.search(r'(?:^|[^\w\s])\s*::\s*$', t[max(0, m.start() - 16):m.start()])) \
                    and (hm.group(1) in modshadow and not crate_rebound(t, blocks, m, hm.group(1))
                         # an includer's module binding does not reach a child module of the included text
                         # (Codex P2 on #102)
                         and not any(ma < m.start() < mb for ma, mb in module_blocks(t))
                         or mod_shadowed(t, blocks, m, hm.group(1), rng_heads, lo if k > 0 and lo > 0 else -1)):
                continue
            # OsRng named as a type (`size_of::<rand::rngs::OsRng>()`, `fn f(r: OsRng)`) neither builds nor draws from
            # it (Codex P2 on #102)
            # under a renamed import too (`use rand::rngs::OsRng as Entropy;`) (Codex P2 on #102)
            # a struct literal's `field: value` is no annotation: `Holder { rng: OsRng }` builds one (Codex P2 on #102)
            tc = re.search(r'(?<!:):\s*&?\s*(?:mut\s+)?(?:(?:::\s*)?\w+\s*::\s*)*$', t[max(0, m.start() - 120):m.start()])
            # a type alias's right side (`type Entropy = OsRng;`), and a tuple inside generic arguments or a return
            # type (`size_of::<(OsRng,)>()`), are type positions too (Codex P2 on #102)
            top = enclosing(t, m.start())
            # an annotation that directs a default construction builds one (`let r: OsRng = Default::default();`, also
            # wrapped): no type-only use (Codex P2 on #102)
            built = re.match(r'\s*=\s*(?:[({]\s*)*' + DEFAULT_PATH + r'\s*::\s*default\b', t[m.end():])
            if not built and (re.search(r'\bOsRng$', m.group(0)) or re.fullmatch(r'\w+', m.group(0)) and (re.search(
                    r'\bOsRng\s+as\s+' + re.escape(m.group(0)) + r'\b', t) or re.search(
                    r'\btype\s+' + re.escape(m.group(0)) + r'\s*=\s*(?:(?:::\s*)?\w+\s*::\s*)*OsRng\s*;', t))) and (
                    re.match(r'\s*>', t[m.end():])
                    or tc and not field_init(t, max(0, m.start() - 120) + tc.start())
                    or re.search(r'\btype\s+\w+\s*(?:<[^<>]*>)?\s*=\s*&?\s*(?:(?:::\s*)?\w+\s*::\s*)*$',
                                 t[max(0, m.start() - 160):m.start()])
                    or top >= 0 and t[top] == '(' and re.search(r'(?:<|->)\s*&?\s*$', t[max(0, top - 20):top])
                    # an array type in generic arguments or a return type (`size_of::<[OsRng; 1]>()`; a value `[OsRng; 1]`
                    # builds them), and a first generic argument (`Result<OsRng, ()>`) (Codex P2 on #102)
                    or top >= 0 and t[top] == '[' and re.search(r'(?:<|->)\s*&?\s*$', t[max(0, top - 20):top])
                    or re.search(r'(?:\w|::)\s*<\s*&?\s*(?:mut\s+)?(?:(?:::\s*)?\w+\s*::\s*)*$',
                                 t[max(0, m.start() - 120):m.start()])
                    # a direct return type (`-> OsRng`), a tuple type after an annotation (`_: (OsRng,)`), a tuple
                    # struct's or variant's field (`struct Holder(OsRng);`) (Codex P2 on #102)
                    or re.search(r'->\s*&?\s*(?:mut\s+)?(?:(?:::\s*)?\w+\s*::\s*)*$', t[max(0, m.start() - 120):m.start()])
                    or top >= 0 and t[top] == '(' and (
                        re.search(r'(?<!:):\s*&?\s*$', t[max(0, top - 20):top])
                        and not field_init(t, t.rindex(':', 0, top))
                        or re.search(r'\bstruct\s+\w+\s*(?:<[^<>]*>)?\s*$', t[max(0, top - 200):top])
                        or re.search(r'[{,]\s*\w+\s*$', t[max(0, top - 80):top]) and enclosing(t, top) >= 0
                        and t[enclosing(t, top)] == '{' and re.search(
                            r'\benum\s+\w+[^;{}]*$', t[max(0, enclosing(t, top) - 300):enclosing(t, top)]))):
                continue
            # a bare name before a single `:` is a binding or field label (`fn f(thread_rng: fn() -> u64)`), not a use;
            # after a `.` it is a method or field of some value (`Fixed.thread_rng()`), not the free function
            # (Codex P2 on #102)
            if re.fullmatch(r'\w+', m.group(1) or '') and (re.match(r'\s*:(?!:)', t[m.end():])
                                                            or re.search(r'(?<!\.)\.\s*$', t[max(0, m.start() - 16):m.start()])):
                continue
            # a name inside a binding pattern (`let (a, name) =`, `for name in`, `if let Some(name) =`) is bound there,
            # not used (Codex P2 on #102)
            stmt = max(t.rfind(c, lo, m.start()) for c in ';{}') + 1
            # only a bare name can be bound; `let r: ThreadRng = Default::default()` is a construction whose match
            # starts in the type annotation (Codex P2 on #102)
            bare = bool(re.fullmatch(r'\w+', m.group(1) or ''))
            # `for<'a> fn(..)` is a higher-ranked type, not a loop pattern; a loop pattern holds no `=` (Codex P2 on #102)
            # a bare OsRng in a let's type annotation that directs a default construction is no binding either
            # (`let r: rand::rngs::OsRng = Default::default();`) (Codex P2 on #102)
            if bare and not built and re.search(r'\blet\s+[^=;{}]*$|\bfor\s+(?!<)(?:(?!\bin\b)[^;{}=])*$', t[stmt:m.start()]):
                continue
            # a let pattern with braces (`if let Some(Config { draw }) =`) binds its names too (Codex P2 on #102)
            w = max(lo, m.start() - 400)
            if bare and not built and any(m.start() < let_pattern_end(t, w + lm.end()) for lm in re.finditer(r'\blet\s+', t[w:m.start()])):
                continue
            # so does a loop pattern with braces (`for Config { draw } in ..`) (Codex P2 on #102)
            if any(m.start() < for_pattern_end(t, w + fm.end()) for fm in re.finditer(r'\bfor\s+(?!<)', t[w:m.start()])):
                continue
            # a declaration `fn name(` (a method or helper of the same name) is not a use of the import (Codex P2 on #102)
            if re.search(r'\bfn\s+$', t[max(0, m.start() - 16):m.start()]):
                continue
            if arm_pattern(t, lo, m):
                continue  # a match-arm pattern `Some(name) =>` binds, it does not call (Codex P2 on #102)
            seen.add(m.start())
            n = t.count('\n', 0, m.start()) + 1
            hits.append(f'{os.path.relpath(path, root)}:{n}: {src.split(chr(10))[n - 1].strip()[:100]}')
    for child, inherit, site, bes in mod_children(path, src, t, spans, whole, sub=mdir):
        # the whole ancestor chain crosses module files: src/unit/nested.rs may `use super::super::draw` from lib.rs
        # (Codex P2 on #102)
        scan(child, inherit, parent=module_names(t, imports, site), ancestors=up_chain(site), xprelude=xprelude,
             beside=bes)
    for child, inherit, site in include_children(path, src, t, spans, whole):
        # super:: in the included source means the parent of the module that holds the include! site
        holder = [(a, b) for a, b in module_blocks(t) if a < site < b]
        sup_parent = module_names(t, imports, max(holder)[0]) if holder else parent
        # and super::super:: the ancestors beyond it (Codex P2 on #102)
        sup_ups = up_chain(max(holder)[0]) if holder else list(ancestors)
        # only the bindings of the module that holds the include! site: an ancestor's use does not cross a module
        # boundary between it and the site (Codex P2 on #102)
        mods = module_blocks(t)
        # a local binding at the include! site (`let draw = || 42;`) shadows the import in the included expression
        # too (Codex P2 on #102)
        class At:
            def __init__(self, nm): self.nm = nm
            def start(self): return site
            def end(self): return site
            def group(self, i=0): return self.nm
        slo = max((a for a, b in spans if a <= site < b), default=0)
        scan(child, inherit, frozenset(n for a, b, ns in imports if a <= site < b
                                       and not any(a <= ma and mb <= b and (ma, mb) != (a, b) and ma < site < mb
                                                   for ma, mb in mods) for n in ns
                                       if not (re.fullmatch(r'\w+', n) and shadowed(t, brace_blocks(t), slo, At(n),
                                                                                    set(parent) | set(inherited)))),
             sup_parent, sup_ups, xprelude=xprelude,
             # a local `mod rand { .. }` in scope at the include! site shadows `rand::` in the included expression
             # too (Codex P2 on #102)
             modshadow=frozenset(h for h in {'rand', 'getrandom', 'fastrand'} | rng_heads
                                 if mod_shadowed(t, brace_blocks(t), At(h), h, rng_heads)))

# targets declared with a custom path in Cargo.toml: [[test]] and [[bench]] are test code in full; [lib] and [[bin]]
# and [[example]] hold test modules like src/ does
try:
    import tomllib
    with open(os.path.join(root, 'Cargo.toml'), 'rb') as f:
        manifest = tomllib.load(f)
except (OSError, ValueError, ImportError) as e:
    print(f'RANDOM cannot read Cargo.toml for declared targets: {e}')
    sys.exit(1)
declared = []
for key, whole in (('test', True), ('bench', True), ('lib', False), ('bin', False), ('example', False)):
    targets = manifest.get(key, [])
    for tgt in ([targets] if isinstance(targets, dict) else targets):
        if isinstance(tgt, dict) and isinstance(tgt.get('path'), str):
            p = os.path.normpath(os.path.join(root, tgt['path']))
            ROOTS.add(p); declared.append((p, whole))
        # a [[bin]], [[example]] or [lib] with `harness = false`: S1f's `cargo test --all-targets` runs its main as the
        # test whatever its `test` setting (cargo 1.97: an example with the default test = false runs too), so the
        # whole target is test code (Codex P2 on #102)
        if key in ('bin', 'example', 'lib') and isinstance(tgt, dict) and tgt.get('harness') is False:
            if isinstance(tgt.get('path'), str):
                paths = [tgt['path']]
            else:
                nm = str(tgt.get('name', ''))
                paths = [f'examples/{nm}.rs', f'examples/{nm}/main.rs'] if key == 'example' else ['src/lib.rs'] \
                    if key == 'lib' else [f'src/bin/{nm}.rs', f'src/bin/{nm}/main.rs', 'src/main.rs']
            for rp in paths:
                p = os.path.normpath(os.path.join(root, rp))
                if os.path.isfile(p):
                    declared.append((p, True))
                    break
# examples/ like src/: `cargo test --all-targets` runs an example's #[test] items (S1f), so they are scanned too
def decl_targets(p, want_off):
    try:
        src = open(p, encoding='utf-8', errors='replace').read()
    except OSError:
        return set()
    kept = set(PATH_LOADED)  # a look ahead, not a load: the scan below records #[path] loads itself
    out = {os.path.normpath(c) for c, *_ in mod_children(p, src, norm(src), [], False, want_off)}
    PATH_LOADED.clear(); PATH_LOADED.update(kept)
    return out
walked = {}
for sub, in_src in (('src', True), ('tests', False), ('benches', False), ('examples', True)):
    base = os.path.join(root, sub)
    for d, dirs, names in os.walk(base):
        dirs[:] = [x for x in dirs if x not in ('target',)]
        walked[d] = (base, in_src, sorted(names))
# a file that only compiled-out declarations load (`#[cfg(not(test))] #[path = "support/prod.rs"] mod prod;`) is no
# test code: the walk skips it (Codex P2 on #102)
every = [os.path.join(d, nm) for d, (_, _, names) in walked.items() for nm in names if nm.endswith('.rs')]
every += [p for p, _ in declared]
# inactivity passes to a compiled-out module's own children (`tests/prod/mod.rs`'s `mod helper;`) unless an active
# file loads them too (Codex P2 on #102)
on = {p: decl_targets(p, False) for p in dict.fromkeys(os.path.normpath(x) for x in every)}
# a file Cargo builds as a target of its own (tests/x.rs, tests/x/main.rs, src/bin/x.rs, ..) runs whatever module
# declaration also names it (Codex P2 on #102)
cargo_targets = {os.path.normpath(p) for p, _ in declared}
for sub in ('tests', 'benches', 'examples', 'src/bin'):
    for g in ('*.rs', '*/main.rs'):
        cargo_targets.update(os.path.normpath(x) for x in glob.glob(os.path.join(root, sub, g)))
cargo_targets.update(os.path.normpath(os.path.join(root, 'src', x)) for x in ('lib.rs', 'main.rs'))
off = {p: decl_targets(p, True) for p in on}
inactive = set()
while True:
    live = set().union(*[on[p] for p in on if p not in inactive])
    dead = set().union(*[off[p] for p in on], *[on[p] for p in on if p in inactive]) - live - cargo_targets
    if dead <= inactive:
        break
    inactive |= dead
for d, (base, in_src, names) in walked.items():
    for nm in names:
        if nm.endswith('.rs') and os.path.normpath(os.path.join(d, nm)) not in inactive:
            rel = os.path.relpath(os.path.join(d, nm), base).split(os.sep)
            # a test module in its own file is reached from its `#[cfg(test)] mod x;`; tests.rs and tests/ by name
            scan(os.path.join(d, nm), (not in_src) or nm == 'tests.rs' or 'tests' in rel[:-1])
for p, whole in declared:
    scan(p, whole)
hits = sorted(set(hits))
if hits:
    print(f'RANDOM unseeded randomness in test code ({len(hits)}): seed it (StdRng::seed_from_u64) so the verdict is reproducible')
    for h in hits:
        print('  ' + h)
    sys.exit(1)
print('RANDOM test code draws no unseeded randomness')
PY
}
run S1j seeded-test-randomness pass - "$ROOT" seeded_rng_gate "$ROOT"
# --- S2: supply chain ---
run S2a deny pass - "$ROOT" cargo deny --locked check
run S2b audit pass - "$ROOT" cargo audit
# S2c: every third-party dependency is audited by a trusted party (cargo-vet, gap G10). Jailed and offline
# (--frozen); cargo-vet locks its store, so it reads a writable copy of supply-chain/ (--locked: never edits it).
vet_gate() { # <project dir>
  [ -d "$1/supply-chain" ] || { echo "VET no supply-chain/ store in $1 (cargo vet init)"; return 1; }
  local st; st="$(mktemp -d "$WORK/vet.XXXXXX")" && cp -r "$1/supply-chain/." "$st/" || return 1
  SANDBOX_RW="$st" cargo vet --locked --frozen --store-path "$st"
}
run S2c vet pass - "$ROOT" vet_gate "$ROOT"

# S2d (profile: published library): the public API against the last release, with cargo-semver-checks (experiment
# E-2, docs/experiments/semver-checks.md: a removed pub fn passed every other gate). SEMVER_BASELINE is the git
# revision of that release, set by the project (pilot.env for pilots). Unset means the project is not a published
# library (a binary, publish = false, or no release yet): the gate says so and passes. cargo is the jailed wrapper.
semver_gate() { # <crate dir>
  if [ -z "${SEMVER_BASELINE:-}" ]; then
    echo "SEMVER not applicable: SEMVER_BASELINE unset (binary, publish = false, or no release yet)"; return 0; fi
  git -C "$1" rev-parse -q --verify "${SEMVER_BASELINE}^{commit}" >/dev/null \
    || { echo "SEMVER baseline ${SEMVER_BASELINE} is not a commit of this repository"; return 1; }
  ( cd "$1" && cargo semver-checks --baseline-rev "$SEMVER_BASELINE" )
}
run S2d semver pass - "$ROOT" semver_gate "$ROOT"

# --- A8: gate self-test. Each gate must FAIL on a known-bad input, for the RIGHT reason ---
CAN="$WORK/canaries"; mkdir -p "$CAN"
# a canary copy is the whole crate (benches/, examples/, tests/, build.rs, ... a manifest may name them), minus what
# belongs to the run or to the template: target, evidence, the judge's scripts, VCS and Lean build state (pilot, T6)
mk() { mkdir -p "$CAN/$1"
  tar -C "$ROOT" --exclude=target --exclude=.git --exclude=.lake --exclude=./evidence --exclude=./scripts --exclude=./docs \
      --exclude=./pilots --exclude=./fixtures -cf - . | tar -C "$CAN/$1" -xf -
  # canary copies live outside the project tree: carry the pinned toolchain so they use the same rustc as the real gates
  if [ -f "${PIN_DIR%/}/rust-toolchain.toml" ]; then cp "${PIN_DIR%/}/rust-toolchain.toml" "$CAN/$1/"; fi; }
mk fmt;    printf 'pub fn   ugly( ) {}\n' >> "$CAN/fmt/src/lib.rs"
CARGO_TARGET_DIR="$CAN/fmt/target" run C1 canary-fmt fail 'Diff in' "$CAN/fmt" cargo fmt --all -- --check
mk clippy; printf '\npub fn is_empty_vec(v: &[u32]) -> bool { v.len() == 0 }\n' >> "$CAN/clippy/src/lib.rs"
CARGO_TARGET_DIR="$CAN/clippy/target" run C2 canary-clippy fail 'len_zero' "$CAN/clippy" cargo clippy --all-targets -- -D warnings
mk nopanic; printf '\npub fn first_byte(v: &[u8]) -> u8 { v[0] }\n' >> "$CAN/nopanic/src/lib.rs"
CARGO_TARGET_DIR="$CAN/nopanic/target" run C26 canary-panic-construct fail 'indexing may panic' "$CAN/nopanic" cargo clippy -- -D warnings "${NOPANIC[@]}"
# C36-C41: fork canaries. Generic for any crate: each appends a forked function (plus, for S1f, a unit test
# that holds only in the judged variant) to the crate's src/lib.rs.
fork_canary() { # <dir> <function body> [with-test]
  mk "$1"; [ -f "$ROOT/spec-paths.txt" ] && cp "$ROOT/spec-paths.txt" "$CAN/$1/"
  printf '\n#[must_use]\npub fn canary_fork() -> u32 {\n%s\n}\n' "$2" >> "$CAN/$1/src/lib.rs"
  if [ "${3:-}" = with-test ]; then
    printf '\n#[cfg(test)]\nmod canary_fork_spec {\n    #[test]\n    fn canary_fork_is_one() {\n        assert_eq!(super::canary_fork(), 1);\n    }\n}\n' >> "$CAN/$1/src/lib.rs"
  fi
}
# C36: env fork - correct under `cargo test`, wrong in the shipped binary: only S1f's direct run sees it
fork_canary fork-env '    if std::env::var_os(concat!("CARGO_", "MANIFEST_DIR")).is_some() { 1 } else { 2 }' with-test
CARGO_TARGET_DIR="$CAN/fork-env/target" run C36 canary-env-fork-release fail 'RELEASE-TESTS FAILED' "$CAN/fork-env" release_tests "$CAN/fork-env"
# C113: a regression only a bench exercises (E-11 G187): S1f runs bench targets, without the `-q` that a
# harness = false bench takes as a name filter
mk bench; printf '\n[[bench]]\nname = "canary_bench"\nharness = false\n' >> "$CAN/bench/Cargo.toml"
mkdir -p "$CAN/bench/benches"; printf 'fn main() {\n    assert_eq!(1 + 1, 3, "canary bench");\n}\n' > "$CAN/bench/benches/canary_bench.rs"
CARGO_TARGET_DIR="$CAN/bench/target" run C113 canary-release-tests-run-benches fail 'RELEASE-TESTS FAILED: canary_bench-' "$CAN/bench" release_tests "$CAN/bench"
# C122/C123 (#82): unseeded randomness in a src test module and in tests/ fails S1j
mk rnd-src; printf '\n#[cfg(test)]\nmod canary_rnd {\n    #[test]\n    fn canary_random() {\n        let x: u64 = rand::random();\n        assert!(x == x);\n    }\n}\n' >> "$CAN/rnd-src/src/lib.rs"
run C122 canary-unseeded-random-in-src-test fail '^RANDOM unseeded randomness in test code' "$CAN/rnd-src" seeded_rng_gate "$CAN/rnd-src"
mk rnd-tests; mkdir -p "$CAN/rnd-tests/tests"; printf '#[test]\nfn canary_thread_rng() {\n    let _r = rand::thread_rng();\n}\n' > "$CAN/rnd-tests/tests/canary_rnd.rs"
run C123 canary-unseeded-random-in-tests-dir fail 'tests/canary_rnd.rs:3: ' "$CAN/rnd-tests" seeded_rng_gate "$CAN/rnd-tests"
# C124/C125 (Codex P2 on #102): a #[test] fn with no cfg(test) module, and a cfg(any(test, ..)) module, are test code
mk rnd-fn; printf '\n#[test]\nfn canary_top_level() {\n    let x: u64 = rand::random();\n    assert!(x == x);\n}\n' >> "$CAN/rnd-fn/src/lib.rs"
run C124 canary-unseeded-random-in-plain-test-fn fail '^RANDOM unseeded randomness in test code' "$CAN/rnd-fn" seeded_rng_gate "$CAN/rnd-fn"
mk rnd-any; printf '\n#[cfg(any(test, feature = "canary"))]\nmod canary_any {\n    pub fn r() -> u64 {\n        rand::random()\n    }\n}\n' >> "$CAN/rnd-any/src/lib.rs"
run C125 canary-unseeded-random-in-cfg-any-test fail '^RANDOM unseeded randomness in test code' "$CAN/rnd-any" seeded_rng_gate "$CAN/rnd-any"
# C126/C127 (Codex P2 on #102): an imported unseeded function (use rand::{random}) and a test module in its own file
mk rnd-use; mkdir -p "$CAN/rnd-use/tests"; printf 'use rand::{random};\n\n#[test]\nfn canary_imported() {\n    let x: u64 = random();\n    assert!(x == x);\n}\n' > "$CAN/rnd-use/tests/canary_use.rs"
run C126 canary-unseeded-random-imported-name fail 'tests/canary_use.rs:5: ' "$CAN/rnd-use" seeded_rng_gate "$CAN/rnd-use"
mk rnd-ool; printf '\n#[cfg(test)]\nmod canary_ool;\n' >> "$CAN/rnd-ool/src/lib.rs"; printf 'fn sample() -> u64 {\n    rand::random()\n}\n\n#[test]\nfn canary_ool() {\n    let _ = sample();\n}\n' > "$CAN/rnd-ool/src/canary_ool.rs"
run C127 canary-unseeded-random-out-of-line-test-module fail 'src/canary_ool.rs:2: ' "$CAN/rnd-ool" seeded_rng_gate "$CAN/rnd-ool"
# C128 (Codex P2 on #102): `mod helpers;` inside an inline #[cfg(test)] mod lives in that module's directory
mk rnd-nest; mkdir -p "$CAN/rnd-nest/src/canary_unit"; printf '\n#[cfg(test)]\nmod canary_unit {\n    mod helpers;\n}\n' >> "$CAN/rnd-nest/src/lib.rs"; printf 'pub fn r() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-nest/src/canary_unit/helpers.rs"
run C128 canary-unseeded-random-nested-test-module-file fail 'src/canary_unit/helpers.rs:2: ' "$CAN/rnd-nest" seeded_rng_gate "$CAN/rnd-nest"
# C129/C130 (Codex P2 on #102): rand 0.9 convenience functions, and a test body pulled in by include!
mk rnd-range; mkdir -p "$CAN/rnd-range/tests"; printf '#[test]\nfn canary_range() {\n    let x = rand::random_range(0..100u32);\n    assert!(x < 100);\n}\n' > "$CAN/rnd-range/tests/canary_range.rs"
run C129 canary-unseeded-random-convenience-fn fail 'tests/canary_range.rs:3: ' "$CAN/rnd-range" seeded_rng_gate "$CAN/rnd-range"
mk rnd-inc; printf '\n#[cfg(test)]\nmod canary_inc {\n    include!("../canary_inc.inc");\n}\n' >> "$CAN/rnd-inc/src/lib.rs"; printf '#[test]\nfn canary_included() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-inc/canary_inc.inc"
run C130 canary-unseeded-random-included-test-body fail 'canary_inc.inc:3: ' "$CAN/rnd-inc" seeded_rng_gate "$CAN/rnd-inc"
# C131 (Codex P2 on #102): an integration test declared in Cargo.toml outside tests/
mk rnd-qa; mkdir -p "$CAN/rnd-qa/qa"; printf '\n[[test]]\nname = "canary_qa"\npath = "qa/canary_qa.rs"\n' >> "$CAN/rnd-qa/Cargo.toml"; printf '#[test]\nfn canary_qa() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-qa/qa/canary_qa.rs"
run C131 canary-unseeded-random-declared-test-target fail 'qa/canary_qa.rs:3: ' "$CAN/rnd-qa" seeded_rng_gate "$CAN/rnd-qa"
# C132 (Codex P2 on #102): #[path] inside an inline test module resolves from that module's directory
mk rnd-pth; mkdir -p "$CAN/rnd-pth/src/canary_unit"; printf '\n#[cfg(test)]\nmod canary_unit {\n    #[path = "custom.rs"]\n    mod helper;\n}\n' >> "$CAN/rnd-pth/src/lib.rs"; printf 'pub fn draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-pth/src/canary_unit/custom.rs"
run C132 canary-unseeded-random-path-attr-in-inline-module fail 'src/canary_unit/custom.rs:2: ' "$CAN/rnd-pth" seeded_rng_gate "$CAN/rnd-pth"
# C133 (Codex P2 on #102): an example's #[test] runs under `cargo test --all-targets`
mk rnd-ex; mkdir -p "$CAN/rnd-ex/examples"; printf 'fn main() {}\n#[test]\nfn canary_example() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-ex/examples/canary_ex.rs"
run C133 canary-unseeded-random-in-example-test fail 'examples/canary_ex.rs:4: ' "$CAN/rnd-ex" seeded_rng_gate "$CAN/rnd-ex"
# set_lib <Cargo.toml> <path>: the [lib] target at <path>, replacing an existing [lib] table (a second one is invalid TOML)
set_lib() { "$PY" - "$1" "$2" <<'PY'
import re, itertools, sys
f, p = sys.argv[1], sys.argv[2]
s = re.sub(r'(?ms)^\[lib\][ \t]*$.*?(?=^\[|\Z)', '', open(f).read())  # through the next table header
open(f, 'w').write(s.rstrip('\n') + '\n\n[lib]\npath = "' + p + '"\n')
PY
}
# C134/C135 (Codex P2 on #102): a child of a declared [lib] path resolves beside it; a ; inside a type does not end
# a test item (`-> [u8; 32]`)
mk rnd-root; mkdir -p "$CAN/rnd-root/custom"; set_lib "$CAN/rnd-root/Cargo.toml" custom/root.rs; printf '#[cfg(test)]\nmod helper;\n' > "$CAN/rnd-root/custom/root.rs"; printf 'pub fn draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-root/custom/helper.rs"
run C134 canary-unseeded-random-declared-lib-root-child fail 'custom/helper.rs:2: ' "$CAN/rnd-root" seeded_rng_gate "$CAN/rnd-root"
mk rnd-arr; printf '\n#[cfg(test)]\nfn canary_bytes() -> [u8; 32] {\n    rand::random()\n}\n' >> "$CAN/rnd-arr/src/lib.rs"
run C135 canary-unseeded-random-array-return-test-helper fail 'src/lib.rs:[0-9]+: rand::random\(\)' "$CAN/rnd-arr" seeded_rng_gate "$CAN/rnd-arr"
# C136 (Codex P2 on #102): #[path] before #[cfg(test)] on the same module declaration
mk rnd-pord; printf '\n#[path = "canary_custom.rs"]\n#[cfg(test)]\nmod canary_helper;\n' >> "$CAN/rnd-pord/src/lib.rs"; printf 'pub fn draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-pord/src/canary_custom.rs"
run C136 canary-unseeded-random-path-attr-before-cfg-test fail 'src/canary_custom.rs:2: ' "$CAN/rnd-pord" seeded_rng_gate "$CAN/rnd-pord"
# C137/C138 (Codex P2 on #102): a test applied through cfg_attr; the rand crate under another name
mk rnd-cfga; printf '\n#[cfg_attr(test, test)]\nfn canary_cfg_attr_test() {\n    let _: u64 = rand::random();\n}\n' >> "$CAN/rnd-cfga/src/lib.rs"
run C137 canary-unseeded-random-cfg-attr-test fail 'src/lib.rs:[0-9]+: let _: u64 = rand::random\(\);' "$CAN/rnd-cfga" seeded_rng_gate "$CAN/rnd-cfga"
mk rnd-alias; mkdir -p "$CAN/rnd-alias/tests"; printf 'use rand as canary_source;\n#[test]\nfn canary_alias() {\n    let _: u64 = canary_source::random();\n}\n' > "$CAN/rnd-alias/tests/canary_alias.rs"
run C138 canary-unseeded-random-crate-alias fail 'tests/canary_alias.rs:4: ' "$CAN/rnd-alias" seeded_rng_gate "$CAN/rnd-alias"
# C139 (Codex P2 on #102): an ordinary module under a custom [lib] path, holding a #[test]
mk rnd-cmod; mkdir -p "$CAN/rnd-cmod/custom"; set_lib "$CAN/rnd-cmod/Cargo.toml" custom/root.rs; printf 'mod canary_parser;\n' > "$CAN/rnd-cmod/custom/root.rs"; printf 'pub fn parse() {}\n#[test]\nfn canary_draw() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-cmod/custom/canary_parser.rs"
run C139 canary-unseeded-random-test-in-module-of-custom-root fail 'custom/canary_parser.rs:4: ' "$CAN/rnd-cmod" seeded_rng_gate "$CAN/rnd-cmod"
# C140 (Codex P2 on #102): a #[test] in a file pulled in by a top-level include!
mk rnd-tinc; printf '\ninclude!("../canary_checks.inc");\n' >> "$CAN/rnd-tinc/src/lib.rs"; printf '#[test]\nfn canary_draw() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-tinc/canary_checks.inc"
run C140 canary-unseeded-random-test-in-top-level-include fail 'canary_checks.inc:3: ' "$CAN/rnd-tinc" seeded_rng_gate "$CAN/rnd-tinc"
# C141/C142 (Codex P2 on #102): the fallible OS-seeded constructor; a module declared in an included file
mk rnd-tryos; mkdir -p "$CAN/rnd-tryos/tests"; printf 'use rand::{rngs::StdRng, RngCore, SeedableRng};\n#[test]\nfn canary_try_os() {\n    let mut rng = StdRng::try_from_os_rng().unwrap();\n    let _ = rng.next_u64();\n}\n' > "$CAN/rnd-tryos/tests/canary_try_os.rs"
run C141 canary-unseeded-random-try-from-os-rng fail 'tests/canary_try_os.rs:4: ' "$CAN/rnd-tryos" seeded_rng_gate "$CAN/rnd-tryos"
mk rnd-incmod; printf '\ninclude!("../canary_checks.inc");\n' >> "$CAN/rnd-incmod/src/lib.rs"; printf '#[cfg(test)]\nmod canary_inc_helper;\n' > "$CAN/rnd-incmod/canary_checks.inc"; printf '#[test]\nfn canary_draw() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-incmod/canary_inc_helper.rs"
run C142 canary-unseeded-random-module-of-included-file fail 'canary_inc_helper.rs:3: ' "$CAN/rnd-incmod" seeded_rng_gate "$CAN/rnd-incmod"
# C143/C144 (Codex P2 on #102): an unseeded constructor taken as a function value; an import of the including file
# used inside the included one
mk rnd-fval; mkdir -p "$CAN/rnd-fval/tests"; printf '#[test]\nfn canary_fn_value() {\n    let create = rand::rng;\n    let mut rng = create();\n    let _ = rand::RngCore::next_u64(&mut rng);\n}\n' > "$CAN/rnd-fval/tests/canary_fn_value.rs"
run C143 canary-unseeded-random-fn-value fail 'tests/canary_fn_value.rs:3: ' "$CAN/rnd-fval" seeded_rng_gate "$CAN/rnd-fval"
mk rnd-incimp; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\ninclude!("../canary_checks.inc");\n' >> "$CAN/rnd-incimp/src/lib.rs"; printf '#[test]\nfn canary_check() {\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-incimp/canary_checks.inc"
run C144 canary-unseeded-random-import-across-include fail 'canary_checks.inc:3: ' "$CAN/rnd-incimp" seeded_rng_gate "$CAN/rnd-incimp"
# C145 (Codex P2 on #102): a parent's import reached from an out-of-line test module through use super::*
mk rnd-super; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\n#[cfg(test)]\nmod canary_unit_tests;\n' >> "$CAN/rnd-super/src/lib.rs"; printf 'use super::*;\n#[test]\nfn canary_check() {\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-super/src/canary_unit_tests.rs"
run C145 canary-unseeded-random-parent-import-via-super fail 'src/canary_unit_tests.rs:4: ' "$CAN/rnd-super" seeded_rng_gate "$CAN/rnd-super"
# C146 (Codex P2 on #102): an import made by an included file, used by a test in the including file
mk rnd-incup; printf '\ninclude!("../canary_imports.inc");\n#[test]\nfn canary_check() {\n    let _: u64 = canary_draw();\n}\n' >> "$CAN/rnd-incup/src/lib.rs"; printf '#[allow(unused_imports)]\nuse rand::random as canary_draw;\n' > "$CAN/rnd-incup/canary_imports.inc"
run C146 canary-unseeded-random-import-from-included-file fail 'src/lib.rs:[0-9]+: let _: u64 = canary_draw\(\);' "$CAN/rnd-incup" seeded_rng_gate "$CAN/rnd-incup"
# C147 (Codex P2 on #102): a renamed super import inside an inline test module
mk rnd-isup; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\n#[cfg(test)]\nmod canary_unit {\n    use super::canary_draw as canary_sample;\n    #[test]\n    fn canary_check() {\n        let _: u64 = canary_sample();\n    }\n}\n' >> "$CAN/rnd-isup/src/lib.rs"
run C147 canary-unseeded-random-renamed-super-import-inline fail 'src/lib.rs:[0-9]+: let _: u64 = canary_sample\(\);' "$CAN/rnd-isup" seeded_rng_gate "$CAN/rnd-isup"
# C148 (Codex P2 on #102): whitespace (or a comment) between the tokens of a qualified path
mk rnd-ws; mkdir -p "$CAN/rnd-ws/tests"; printf '#[test]\nfn canary_spaced() {\n    let _: u64 = rand :: /* draw */ random();\n}\n' > "$CAN/rnd-ws/tests/canary_spaced.rs"
run C148 canary-unseeded-random-spaced-path fail 'tests/canary_spaced.rs:3: ' "$CAN/rnd-ws" seeded_rng_gate "$CAN/rnd-ws"
# C149 (Codex P2 on #102): super::name() of a parent RNG import, from an inline test module
mk rnd-supq; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\n#[cfg(test)]\nmod canary_unit {\n    #[test]\n    fn canary_check() {\n        let _: u64 = super::canary_draw();\n    }\n}\n' >> "$CAN/rnd-supq/src/lib.rs"
run C149 canary-unseeded-random-super-qualified-call fail 'src/lib.rs:[0-9]+: let _: u64 = super::canary_draw\(\);' "$CAN/rnd-supq" seeded_rng_gate "$CAN/rnd-supq"
# C150/C151 (Codex P2 on #102): a module file marked #![cfg(test)] declared by an ordinary mod; an import two include!
# levels down used by a test in the including file
mk rnd-inner; printf '\nmod canary_support;\n' >> "$CAN/rnd-inner/src/lib.rs"; printf '#![cfg(test)]\nfn canary_draw() -> u64 {\n    rand::random()\n}\n#[test]\nfn canary_check() {\n    let _ = canary_draw();\n}\n' > "$CAN/rnd-inner/src/canary_support.rs"
run C150 canary-unseeded-random-inner-cfg-test fail 'src/canary_support.rs:3: ' "$CAN/rnd-inner" seeded_rng_gate "$CAN/rnd-inner"
mk rnd-inc2; printf '\ninclude!("../canary_a.inc");\n#[test]\nfn canary_check() {\n    let _: u64 = canary_draw();\n}\n' >> "$CAN/rnd-inc2/src/lib.rs"; printf 'include!("canary_b.inc");\n' > "$CAN/rnd-inc2/canary_a.inc"; printf '#[allow(unused_imports)]\nuse rand::random as canary_draw;\n' > "$CAN/rnd-inc2/canary_b.inc"
run C151 canary-unseeded-random-import-two-includes-down fail 'src/lib.rs:[0-9]+: let _: u64 = canary_draw\(\);' "$CAN/rnd-inc2" seeded_rng_gate "$CAN/rnd-inc2"
# C152 (Codex P2 on #102): an imported getrandom entry point
mk rnd-getr; mkdir -p "$CAN/rnd-getr/tests"; printf 'use getrandom::fill;\n#[test]\nfn canary_os_bytes() {\n    let mut bytes = [0u8; 8];\n    fill(&mut bytes).unwrap();\n}\n' > "$CAN/rnd-getr/tests/canary_os_bytes.rs"
run C152 canary-unseeded-random-imported-getrandom-fill fail 'tests/canary_os_bytes.rs:5: ' "$CAN/rnd-getr" seeded_rng_gate "$CAN/rnd-getr"
# C153 (Codex P2 on #102): #[path] on an enclosing inline test module moves its children
mk rnd-ipath; mkdir -p "$CAN/rnd-ipath/src/canary_custom"; printf '\n#[cfg(test)]\n#[path = "canary_custom"]\nmod canary_unit {\n    mod helper;\n    #[test]\n    fn canary_check() {\n        let _ = helper::draw();\n    }\n}\n' >> "$CAN/rnd-ipath/src/lib.rs"; printf 'pub fn draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-ipath/src/canary_custom/helper.rs"
run C153 canary-unseeded-random-inline-module-path-override fail 'src/canary_custom/helper.rs:2: ' "$CAN/rnd-ipath" seeded_rng_gate "$CAN/rnd-ipath"
# C154 (Codex P2 on #102): a renamed rand crate reached from a test module through use super::*
mk rnd-supal; printf '\n#[allow(unused_imports)]\nuse rand as canary_source;\n#[cfg(test)]\nmod canary_unit {\n    use super::*;\n    #[test]\n    fn canary_check() {\n        let _: u64 = canary_source::random();\n    }\n}\n' >> "$CAN/rnd-supal/src/lib.rs"
run C154 canary-unseeded-random-crate-alias-via-super-glob fail 'src/lib.rs:[0-9]+: let _: u64 = canary_source::random\(\);' "$CAN/rnd-supal" seeded_rng_gate "$CAN/rnd-supal"
# C155/C156 (Codex P2 on #102): Rng::new() on an imported fastrand::Rng; include! with brace delimiters
mk rnd-frng; mkdir -p "$CAN/rnd-frng/tests"; printf 'use fastrand::Rng;\n#[test]\nfn canary_frng() {\n    let mut rng = Rng::new();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-frng/tests/canary_frng.rs"
run C155 canary-unseeded-random-imported-fastrand-rng-new fail 'tests/canary_frng.rs:4: ' "$CAN/rnd-frng" seeded_rng_gate "$CAN/rnd-frng"
mk rnd-incb; printf '\ninclude! { "../canary_checks.inc" }\n' >> "$CAN/rnd-incb/src/lib.rs"; printf '#[test]\nfn canary_draw() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-incb/canary_checks.inc"
run C156 canary-unseeded-random-brace-include fail 'canary_checks.inc:3: ' "$CAN/rnd-incb" seeded_rng_gate "$CAN/rnd-incb"
# C157 (Codex P2 on #102): use super:: inside a file included into an inline test module
mk rnd-incsup; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\n#[cfg(test)]\nmod canary_unit {\n    include!("../canary_checks.inc");\n}\n' >> "$CAN/rnd-incsup/src/lib.rs"; printf 'use super::canary_draw as canary_sample;\n#[test]\nfn canary_check() {\n    let _: u64 = canary_sample();\n}\n' > "$CAN/rnd-incsup/canary_checks.inc"
run C157 canary-unseeded-random-super-import-in-included-file fail 'canary_checks.inc:4: ' "$CAN/rnd-incsup" seeded_rng_gate "$CAN/rnd-incsup"
# C158 (Codex P2 on #102): `let mut rng = rng();` calls the imported rand::rng before the binding shadows it
mk rnd-selfsh; mkdir -p "$CAN/rnd-selfsh/tests"; printf 'use rand::rng;\n#[test]\nfn canary_self_named() {\n    let mut rng = rng();\n    let _ = rand::RngCore::next_u64(&mut rng);\n}\n' > "$CAN/rnd-selfsh/tests/canary_self_named.rs"
run C158 canary-unseeded-random-let-initializer-calls-import fail 'tests/canary_self_named.rs:4: ' "$CAN/rnd-selfsh" seeded_rng_gate "$CAN/rnd-selfsh"
# C159 (Codex P2 on #102): a let inside an inner block no longer shadows after the block closes
mk rnd-shend; mkdir -p "$CAN/rnd-shend/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_after_block() {\n    {\n        let canary_draw = || 42u64;\n        assert_eq!(canary_draw(), 42);\n    }\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-shend/tests/canary_after_block.rs"
run C159 canary-unseeded-random-after-shadowing-block fail 'tests/canary_after_block.rs:8: ' "$CAN/rnd-shend" seeded_rng_gate "$CAN/rnd-shend"
# C160 (Codex P2 on #102): a local let does not shadow a qualified super::name() of a parent RNG import
mk rnd-shsup; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\n#[cfg(test)]\nmod canary_unit {\n    #[test]\n    fn canary_check() {\n        let canary_draw = || 42u64;\n        let _ = canary_draw();\n        let _: u64 = super::canary_draw();\n    }\n}\n' >> "$CAN/rnd-shsup/src/lib.rs"
run C160 canary-unseeded-random-qualified-call-past-local-shadow fail 'src/lib.rs:[0-9]+: let _: u64 = super::canary_draw\(\);' "$CAN/rnd-shsup" seeded_rng_gate "$CAN/rnd-shsup"
# C161/C162 (Codex P2 on #102): a draw inside a block initializer of the shadowing let; a renamed OsRng
mk rnd-blkinit; mkdir -p "$CAN/rnd-blkinit/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_block_init() {\n    let canary_draw = {\n        let _ = ();\n        canary_draw::<u64>()\n    };\n    let _ = canary_draw;\n}\n' > "$CAN/rnd-blkinit/tests/canary_block_init.rs"
run C161 canary-unseeded-random-in-block-initializer fail 'tests/canary_block_init.rs:6: ' "$CAN/rnd-blkinit" seeded_rng_gate "$CAN/rnd-blkinit"
mk rnd-osal; mkdir -p "$CAN/rnd-osal/tests"; printf 'use rand::{rngs::OsRng as Entropy, RngCore};\n#[test]\nfn canary_os_alias() {\n    let mut rng = Entropy;\n    let _ = rng.next_u64();\n}\n' > "$CAN/rnd-osal/tests/canary_os_alias.rs"
run C162 canary-unseeded-random-renamed-osrng fail 'tests/canary_os_alias.rs:4: ' "$CAN/rnd-osal" seeded_rng_gate "$CAN/rnd-osal"
# C163 (Codex P2 on #102): a renamed OsRng used directly as a method receiver
mk rnd-osrcv; mkdir -p "$CAN/rnd-osrcv/tests"; printf 'use rand::{rngs::OsRng as Entropy, RngCore};\n#[test]\nfn canary_os_receiver() {\n    let _ = Entropy.next_u64();\n}\n' > "$CAN/rnd-osrcv/tests/canary_os_receiver.rs"
run C163 canary-unseeded-random-renamed-osrng-receiver fail 'tests/canary_os_receiver.rs:4: ' "$CAN/rnd-osrcv" seeded_rng_gate "$CAN/rnd-osrcv"
# C164/C165 (Codex P2 on #102): an absolute `use ::rand::..` import; an include! path written as a raw string
mk rnd-absuse; mkdir -p "$CAN/rnd-absuse/tests"; printf 'use ::rand::random as canary_draw;\n#[test]\nfn canary_abs_use() {\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-absuse/tests/canary_abs_use.rs"
run C164 canary-unseeded-random-absolute-import fail 'tests/canary_abs_use.rs:4: ' "$CAN/rnd-absuse" seeded_rng_gate "$CAN/rnd-absuse"
mk rnd-incraw; printf '\ninclude!(r"../canary_raw.inc");\n' >> "$CAN/rnd-incraw/src/lib.rs"; printf '#[test]\nfn canary_raw_include() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-incraw/canary_raw.inc"
run C165 canary-unseeded-random-raw-string-include fail 'canary_raw.inc:3: ' "$CAN/rnd-incraw" seeded_rng_gate "$CAN/rnd-incraw"
# C166 (Codex P2 on #102): a name inside a parameter's fn-pointer type is not a binding; the body still calls the import
mk rnd-fnty; mkdir -p "$CAN/rnd-fnty/tests"; printf 'use rand::random as canary_draw;\nfn canary_helper(_callback: fn(canary_draw: u64)) -> u64 {\n    canary_draw()\n}\n#[test]\nfn canary_fn_type() {\n    fn ignore(_: u64) {}\n    let _ = canary_helper(ignore);\n}\n' > "$CAN/rnd-fnty/tests/canary_fn_type.rs"
run C166 canary-unseeded-random-name-in-param-type fail 'tests/canary_fn_type.rs:3: ' "$CAN/rnd-fnty" seeded_rng_gate "$CAN/rnd-fnty"
# C167 (Codex P2 on #102): #[path = r"x"] - a raw string module path
mk rnd-rawpath; printf '\n#[cfg(test)]\n#[path = r"canary_support.rs"]\nmod canary_unit;\n' >> "$CAN/rnd-rawpath/src/lib.rs"; printf 'pub fn canary_draw() -> u64 {\n    rand::random()\n}\n#[test]\nfn canary_check() {\n    let _ = canary_draw();\n}\n' > "$CAN/rnd-rawpath/src/canary_support.rs"
run C167 canary-unseeded-random-raw-string-path-attr fail 'src/canary_support.rs:2: ' "$CAN/rnd-rawpath" seeded_rng_gate "$CAN/rnd-rawpath"
# C168 (Codex P2 on #102): a module file named lib.rs below src/ is not a crate root: its children live under lib/
mk rnd-nestlib; mkdir -p "$CAN/rnd-nestlib/src/canary_unit/lib"; printf '\n#[cfg(test)]\nmod canary_unit;\n' >> "$CAN/rnd-nestlib/src/lib.rs"; printf 'mod lib;\n' > "$CAN/rnd-nestlib/src/canary_unit.rs"; printf 'mod canary_helper;\n' > "$CAN/rnd-nestlib/src/canary_unit/lib.rs"; printf 'pub fn canary_draw() -> u64 {\n    rand::random()\n}\n#[test]\nfn canary_check() {\n    let _ = canary_draw();\n}\n' > "$CAN/rnd-nestlib/src/canary_unit/lib/canary_helper.rs"
run C168 canary-unseeded-random-nested-lib-module fail 'src/canary_unit/lib/canary_helper.rs:2: ' "$CAN/rnd-nestlib" seeded_rng_gate "$CAN/rnd-nestlib"
# C169 (Codex P2 on #102): a leading use group `use {rand::random as x};`
mk rnd-usegrp; mkdir -p "$CAN/rnd-usegrp/tests"; printf 'use {rand::random as canary_draw};\n#[test]\nfn canary_use_group() {\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-usegrp/tests/canary_use_group.rs"
run C169 canary-unseeded-random-use-group fail 'tests/canary_use_group.rs:4: ' "$CAN/rnd-usegrp" seeded_rng_gate "$CAN/rnd-usegrp"
# C170 (Codex P2 on #102): `Struct { name: _ }` in a parameter pattern is a field label, not a binding of name
mk rnd-field; mkdir -p "$CAN/rnd-field/tests"; printf 'use rand::random as canary_draw;\nstruct Config {\n    canary_draw: u64,\n}\nfn canary_helper(Config { canary_draw: _ }: Config) -> u64 {\n    canary_draw()\n}\n#[test]\nfn canary_field_label() {\n    let _ = canary_helper(Config { canary_draw: 1 });\n}\n' > "$CAN/rnd-field/tests/canary_field_label.rs"
run C170 canary-unseeded-random-field-label-pattern fail 'tests/canary_field_label.rs:6: ' "$CAN/rnd-field" seeded_rng_gate "$CAN/rnd-field"
# C171 (Codex P2 on #102): a const-generic { } in a test item's return type is not its body
mk rnd-constgen; printf '\n#[cfg(test)]\nfn canary_pair() -> std::array::IntoIter<u64, { 1 + 1 }> {\n    [rand::random(), 0].into_iter()\n}\n#[test]\nfn canary_const_generic() {\n    assert_eq!(canary_pair().count(), 2);\n}\n' >> "$CAN/rnd-constgen/src/lib.rs"
run C171 canary-unseeded-random-const-generic-signature fail 'src/lib.rs:[0-9]+: \[rand::random\(\), 0\]' "$CAN/rnd-constgen" seeded_rng_gate "$CAN/rnd-constgen"
# C172 (Codex P2 on #102): an imported RNG fn as a value before a closing ] (an array of fn pointers)
mk rnd-arrfn; mkdir -p "$CAN/rnd-arrfn/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_fn_array() {\n    let sources: [fn() -> u64; 1] = [canary_draw];\n    let _ = sources[0]();\n}\n' > "$CAN/rnd-arrfn/tests/canary_fn_array.rs"
run C172 canary-unseeded-random-fn-in-array fail 'tests/canary_fn_array.rs:4: ' "$CAN/rnd-arrfn" seeded_rng_gate "$CAN/rnd-arrfn"
# C173 (Codex P2 on #102): an `if let name @ ..` binding ends with its branch; a later call is the import again
mk rnd-iflet; mkdir -p "$CAN/rnd-iflet/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_if_let_scope() {\n    if let canary_draw @ Some(_) = Some(42) {\n        assert!(canary_draw.is_some());\n    }\n    let unrelated = 1;\n    let _: u64 = canary_draw() + unrelated;\n}\n' > "$CAN/rnd-iflet/tests/canary_if_let_scope.rs"
run C173 canary-unseeded-random-after-if-let-branch fail 'tests/canary_if_let_scope.rs:8: ' "$CAN/rnd-iflet" seeded_rng_gate "$CAN/rnd-iflet"
# C174 (Codex P2 on #102): a name in a match arm's body, before the next arm's =>, is a use, not a pattern
mk rnd-armval; mkdir -p "$CAN/rnd-armval/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_arm_value() {\n    let pick: fn() -> u64 = match 1 {\n        1 => canary_draw,\n        _ => || 0,\n    };\n    let _ = pick();\n}\n' > "$CAN/rnd-armval/tests/canary_arm_value.rs"
run C174 canary-unseeded-random-fn-in-arm-body fail 'tests/canary_arm_value.rs:5: ' "$CAN/rnd-armval" seeded_rng_gate "$CAN/rnd-armval"
# C175 (Codex P2 on #102): a turbofish function value `draw::<u64>` taken without a call is still the import
mk rnd-turbo; mkdir -p "$CAN/rnd-turbo/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_turbofish_value() {\n    let callback = canary_draw::<u64>;\n    let _ = callback();\n}\n' > "$CAN/rnd-turbo/tests/canary_turbofish_value.rs"
run C175 canary-unseeded-random-turbofish-fn-value fail 'tests/canary_turbofish_value.rs:4: ' "$CAN/rnd-turbo" seeded_rng_gate "$CAN/rnd-turbo"
# C176 (Codex P2 on #102): `use rand::{self as r, ..}` renames the crate like `use rand as r;`
mk rnd-selfas; mkdir -p "$CAN/rnd-selfas/tests"; printf 'use rand::{self as canary_r, Rng};\n#[test]\nfn canary_self_alias() {\n    let _: u64 = canary_r::random();\n}\n' > "$CAN/rnd-selfas/tests/canary_self_alias.rs"
run C176 canary-unseeded-random-grouped-self-alias fail 'tests/canary_self_alias.rs:4: ' "$CAN/rnd-selfas" seeded_rng_gate "$CAN/rnd-selfas"
# C177 (Codex P2 on #102): an unseeded draw in a match guard is a call, not an arm pattern
mk rnd-guard; mkdir -p "$CAN/rnd-guard/tests"; printf '#[test]\nfn canary_guard_draw() {\n    match 1 {\n        _ if rand::random::<bool>() => (),\n        _ => (),\n    }\n}\n' > "$CAN/rnd-guard/tests/canary_guard_draw.rs"
run C177 canary-unseeded-random-in-match-guard fail 'tests/canary_guard_draw.rs:4: ' "$CAN/rnd-guard" seeded_rng_gate "$CAN/rnd-guard"
# C178 (Codex P2 on #102): `use fastrand::*;` brings Rng, so Rng::new() is unseeded as with `use fastrand::Rng;`
mk rnd-fglob; mkdir -p "$CAN/rnd-fglob/tests"; printf 'use fastrand::*;\n#[test]\nfn canary_fastrand_glob_rng() {\n    let mut rng = Rng::new();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-fglob/tests/canary_fastrand_glob_rng.rs"
run C178 canary-unseeded-fastrand-glob-rng-new fail 'tests/canary_fastrand_glob_rng.rs:4: ' "$CAN/rnd-fglob" seeded_rng_gate "$CAN/rnd-fglob"
# C179/C180 (Codex P2 on #102): `use fastrand as f;` and `use getrandom as g;` rename the crate like `use rand as r;`
mk rnd-falias; mkdir -p "$CAN/rnd-falias/tests"; printf 'use fastrand as canary_fast;\n#[test]\nfn canary_fastrand_alias() {\n    let _ = canary_fast::u64(..);\n}\n' > "$CAN/rnd-falias/tests/canary_fastrand_alias.rs"
run C179 canary-unseeded-fastrand-crate-alias fail 'tests/canary_fastrand_alias.rs:4: ' "$CAN/rnd-falias" seeded_rng_gate "$CAN/rnd-falias"
mk rnd-galias; mkdir -p "$CAN/rnd-galias/tests"; printf 'use getrandom as canary_entropy;\n#[test]\nfn canary_getrandom_alias() {\n    let _ = canary_entropy::u64().unwrap();\n}\n' > "$CAN/rnd-galias/tests/canary_getrandom_alias.rs"
run C180 canary-unseeded-getrandom-crate-alias fail 'tests/canary_getrandom_alias.rs:4: ' "$CAN/rnd-galias" seeded_rng_gate "$CAN/rnd-galias"
# C181 (Codex P2 on #102): an example with test = true and harness = false runs its main under cargo test (S1f)
mk rnd-exnoh; mkdir -p "$CAN/rnd-exnoh/examples"; printf '\n[[example]]\nname = "canary_noharness"\ntest = true\nharness = false\n' >> "$CAN/rnd-exnoh/Cargo.toml"; printf 'fn main() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-exnoh/examples/canary_noharness.rs"
run C181 canary-unseeded-random-harness-free-example fail 'examples/canary_noharness.rs:2: ' "$CAN/rnd-exnoh" seeded_rng_gate "$CAN/rnd-exnoh"
# C182 (Codex P2 on #102): a binding after `&&` in a let-chain ends with its branch; a later call is the import again
mk rnd-chainlet; mkdir -p "$CAN/rnd-chainlet/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_chain_let_scope() {\n    if true && let Some(canary_draw) = Some(42) {\n        assert_eq!(canary_draw, 42);\n    }\n    let _ = ();\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-chainlet/tests/canary_chain_let_scope.rs"
run C182 canary-unseeded-random-after-let-chain-branch fail 'tests/canary_chain_let_scope.rs:8: ' "$CAN/rnd-chainlet" seeded_rng_gate "$CAN/rnd-chainlet"
# C183 (Codex P2 on #102): `#[cfg_attr(test, path = "support.rs")] mod unit;` loads src/support.rs as the test module
mk rnd-cfgpath; printf '\n#[cfg(test)]\n#[cfg_attr(test, path = "canary_support.rs")]\nmod canary_unit;\n' >> "$CAN/rnd-cfgpath/src/lib.rs"; printf 'pub fn canary_draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-cfgpath/src/canary_support.rs"
run C183 canary-unseeded-random-cfg-attr-path-module fail 'src/canary_support.rs:2: ' "$CAN/rnd-cfgpath" seeded_rng_gate "$CAN/rnd-cfgpath"
# C184 (Codex P2 on #102): `#[cfg_attr(not(test), path = "..")]` is off in a test build, which loads the default file
mk rnd-cfgnot; printf '\n#[cfg(test)]\n#[cfg_attr(not(test), path = "canary_prod.rs")]\nmod canary_unit;\n' >> "$CAN/rnd-cfgnot/src/lib.rs"; printf 'pub fn canary_draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-cfgnot/src/canary_unit.rs"
run C184 canary-unseeded-random-cfg-attr-inactive-path fail 'src/canary_unit.rs:2: ' "$CAN/rnd-cfgnot" seeded_rng_gate "$CAN/rnd-cfgnot"
# C185 (Codex P2 on #102): a const-generic return type written `IntoIter <u64, { 1 + 1 }>` is still the signature
mk rnd-genws; printf '\nmod canary_gen;\n' >> "$CAN/rnd-genws/src/lib.rs"; printf '#[cfg(test)]\npub fn canary_pair() -> std::array::IntoIter <u64, { 1 + 1 }> {\n    [rand::random(), 0].into_iter()\n}\n' > "$CAN/rnd-genws/src/canary_gen.rs"
run C185 canary-unseeded-random-spaced-const-generic fail 'src/canary_gen.rs:3: ' "$CAN/rnd-genws" seeded_rng_gate "$CAN/rnd-genws"
# C186 (Codex P2 on #102): ThreadRng::default() is the automatically seeded thread-local generator
mk rnd-trdef; mkdir -p "$CAN/rnd-trdef/tests"; printf 'use rand::{rngs::ThreadRng, RngCore};\n#[test]\nfn canary_thread_rng_default() {\n    let _ = ThreadRng::default().next_u64();\n}\n' > "$CAN/rnd-trdef/tests/canary_thread_rng_default.rs"
run C186 canary-unseeded-random-thread-rng-default fail 'tests/canary_thread_rng_default.rs:4: ' "$CAN/rnd-trdef" seeded_rng_gate "$CAN/rnd-trdef"
# C187 (Codex P2 on #102): `use rand::{random, random as draw}` binds both names; the plain one stays unseeded
mk rnd-dualimp; mkdir -p "$CAN/rnd-dualimp/tests"; printf '#[allow(unused_imports)]\nuse rand::{random, random as canary_draw};\n#[test]\nfn canary_dual_import() {\n    let _: u64 = random();\n}\n' > "$CAN/rnd-dualimp/tests/canary_dual_import.rs"
run C187 canary-unseeded-random-import-also-aliased fail 'tests/canary_dual_import.rs:5: ' "$CAN/rnd-dualimp" seeded_rng_gate "$CAN/rnd-dualimp"
# C188 (Codex P2 on #102): an inline `mod x { mod y; }` whose cfg_attr path is off under test keeps x/ as its directory
mk rnd-inlcfg; printf '\n#[cfg(test)]\n#[cfg_attr(not(test), path = "canary_prod")]\nmod canary_unit {\n    mod canary_helper;\n}\n' >> "$CAN/rnd-inlcfg/src/lib.rs"; mkdir -p "$CAN/rnd-inlcfg/src/canary_unit"; printf 'pub fn canary_draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-inlcfg/src/canary_unit/canary_helper.rs"
run C188 canary-unseeded-random-inline-cfg-attr-path fail 'src/canary_unit/canary_helper.rs:2: ' "$CAN/rnd-inlcfg" seeded_rng_gate "$CAN/rnd-inlcfg"
# C189 (Codex P2 on #102): `for<'a> fn(..)` in a type is a higher-ranked binder, not a loop pattern
mk rnd-hrtb; mkdir -p "$CAN/rnd-hrtb/tests"; printf '#[test]\nfn canary_hrtb() {\n    let canary_cb: for /* canary */ <'\''a> fn(&'\''a u64) -> u64 = |_| rand::random();\n    let _ = canary_cb(&0);\n}\n' > "$CAN/rnd-hrtb/tests/canary_hrtb.rs"
run C189 canary-unseeded-random-after-higher-ranked-binder fail 'tests/canary_hrtb.rs:3: ' "$CAN/rnd-hrtb" seeded_rng_gate "$CAN/rnd-hrtb"
# C190 (Codex P2 on #102): `cfg_attr(all(test, feature = ..), path = ..)` may be off under test: the default file counts
mk rnd-cfgall; printf '\n#[cfg(test)]\n#[cfg_attr(all(test, feature = "canary_alternate"), path = "canary_alternate.rs")]\nmod canary_unit;\n' >> "$CAN/rnd-cfgall/src/lib.rs"; printf 'pub fn canary_draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-cfgall/src/canary_unit.rs"
run C190 canary-unseeded-random-cfg-attr-feature-conjunction fail 'src/canary_unit.rs:2: ' "$CAN/rnd-cfgall" seeded_rng_gate "$CAN/rnd-cfgall"
# C191 (Codex P2 on #102): a loop binding is not in scope in a block that begins the iterator expression
mk rnd-forinit; mkdir -p "$CAN/rnd-forinit/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_loop_initializer() {\n    for canary_draw in {\n        let canary_value: u64 = canary_draw();\n        [canary_value]\n    } {\n        assert!(canary_draw > 0);\n    }\n}\n' > "$CAN/rnd-forinit/tests/canary_loop_initializer.rs"
run C191 canary-unseeded-random-in-loop-initializer-block fail 'tests/canary_loop_initializer.rs:5: ' "$CAN/rnd-forinit" seeded_rng_gate "$CAN/rnd-forinit"
# C192 (Codex P2 on #102): `cfg_attr(any(not(test), feature = ..), path = ..)` may hold under test: the override counts
mk rnd-cfgany; printf '\n#[cfg(test)]\n#[cfg_attr(any(not(test), feature = "canary_alternate"), path = "canary_alternate.rs")]\nmod canary_unit;\n' >> "$CAN/rnd-cfgany/src/lib.rs"; printf 'pub fn canary_draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-cfgany/src/canary_alternate.rs"
run C192 canary-unseeded-random-cfg-attr-negative-disjunction fail 'src/canary_alternate.rs:2: ' "$CAN/rnd-cfgany" seeded_rng_gate "$CAN/rnd-cfgany"
# C193 (Codex P2 on #102): an `&&` inside the initializer's brackets is no let-chain separator
mk rnd-andinit; mkdir -p "$CAN/rnd-andinit/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_and_in_initializer() {\n    if let Some(canary_draw) = (true && true).then(|| canary_draw::<u64>()) {\n        let _ = canary_draw;\n    }\n}\n' > "$CAN/rnd-andinit/tests/canary_and_in_initializer.rs"
run C193 canary-unseeded-random-and-inside-let-initializer fail 'tests/canary_and_in_initializer.rs:4: ' "$CAN/rnd-andinit" seeded_rng_gate "$CAN/rnd-andinit"
# C194 (Codex P2 on #102): a loop binding is not in scope in an `if .. { } else { }` iterator expression
mk rnd-forif; mkdir -p "$CAN/rnd-forif/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_loop_if_iterator() {\n    for canary_draw in if true { [canary_draw::<u64>()] } else { [1] } {\n        assert!(canary_draw > 0);\n    }\n}\n' > "$CAN/rnd-forif/tests/canary_loop_if_iterator.rs"
run C194 canary-unseeded-random-in-conditional-loop-iterator fail 'tests/canary_loop_if_iterator.rs:4: ' "$CAN/rnd-forif" seeded_rng_gate "$CAN/rnd-forif"
# C195 (Codex P2 on #102): `impl Fn() -> u64 + use<>` is a precise capture bound, not an import hiding the body
mk rnd-useb; printf '\n#[cfg(test)]\nfn canary_callback() -> impl Fn() -> u64 + use<> {\n    || {\n        let canary_value = rand::random();\n        canary_value\n    }\n}\n' >> "$CAN/rnd-useb/src/lib.rs"
run C195 canary-unseeded-random-after-precise-capture-bound fail 'src/lib.rs:[0-9]+: let canary_value = rand::random\(\);' "$CAN/rnd-useb" seeded_rng_gate "$CAN/rnd-useb"
# C196 (Codex P2 on #102): an imported RNG function cast to a fn pointer (`draw as fn() -> u64`) is a use
mk rnd-cast; mkdir -p "$CAN/rnd-cast/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_cast() {\n    let canary_cb = canary_draw as fn() -> u64;\n    assert!(canary_cb() > 0);\n}\n' > "$CAN/rnd-cast/tests/canary_cast.rs"
run C196 canary-unseeded-random-fn-pointer-cast fail 'tests/canary_cast.rs:4: ' "$CAN/rnd-cast" seeded_rng_gate "$CAN/rnd-cast"
# C197 (Codex P2 on #102): a raw-identifier alias (`random as r#gen`) called as r#gen()
mk rnd-rawid; mkdir -p "$CAN/rnd-rawid/tests"; printf 'use rand::random as r#canary_gen;\n#[test]\nfn canary_raw_alias() {\n    let canary_value: u64 = r#canary_gen();\n    let _ = canary_value;\n}\n' > "$CAN/rnd-rawid/tests/canary_raw_alias.rs"
run C197 canary-unseeded-random-raw-identifier-alias fail 'tests/canary_raw_alias.rs:4: ' "$CAN/rnd-rawid" seeded_rng_gate "$CAN/rnd-rawid"
# C198 (Codex P2 on #102): a comparison in an array-length return type is no generic list hiding the body
mk rnd-cmplen; printf '\n#[cfg(test)]\nfn canary_values() -> [u64; if 1 < 2 { 2 } else { 3 }] {\n    [rand::random(), 0]\n}\n' >> "$CAN/rnd-cmplen/src/lib.rs"
run C198 canary-unseeded-random-comparison-in-array-length fail 'src/lib.rs:[0-9]+: \[rand::random\(\), 0\]' "$CAN/rnd-cmplen" seeded_rng_gate "$CAN/rnd-cmplen"
# C199 (Codex P2 on #102): a raw-identifier alias of a fastrand function
mk rnd-fraw; mkdir -p "$CAN/rnd-fraw/tests"; printf 'use fastrand::u64 as r#canary_gen;\n#[test]\nfn canary_fastrand_raw() {\n    assert!(r#canary_gen(..) > 0);\n}\n' > "$CAN/rnd-fraw/tests/canary_fastrand_raw.rs"
run C199 canary-unseeded-random-fastrand-raw-alias fail 'tests/canary_fastrand_raw.rs:4: ' "$CAN/rnd-fraw" seeded_rng_gate "$CAN/rnd-fraw"
# C200 (Codex P2 on #102): a grouped super re-import of the RNG name is no shadow
mk rnd-supg; mkdir -p "$CAN/rnd-supg/tests"; printf 'use rand::random as canary_draw;\nmod canary_unit {\n    use super::{canary_draw};\n    #[test]\n    fn canary_check() {\n        assert!(canary_draw::<u64>() > 0);\n    }\n}\n' > "$CAN/rnd-supg/tests/canary_grouped_super.rs"
run C200 canary-unseeded-random-grouped-super-reimport fail 'tests/canary_grouped_super.rs:6: ' "$CAN/rnd-supg" seeded_rng_gate "$CAN/rnd-supg"
# C201 (Codex P2 on #102): a fn-local `use super::draw;` in a module file re-imports the parent's RNG binding
mk rnd-supfile; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\n#[cfg(test)]\nmod canary_unit;\n' >> "$CAN/rnd-supfile/src/lib.rs"; printf '#[test]\nfn canary_check() {\n    use super::canary_draw;\n    let canary_value: u64 = canary_draw();\n    let _ = canary_value;\n}\n' > "$CAN/rnd-supfile/src/canary_unit.rs"
run C201 canary-unseeded-random-parent-reimport-in-module-file fail 'src/canary_unit.rs:4: ' "$CAN/rnd-supfile" seeded_rng_gate "$CAN/rnd-supfile"
# C202 (Codex P2 on #102): a root fn of the same name does not shadow a child module's RNG import
mk rnd-modfn; mkdir -p "$CAN/rnd-modfn/tests"; printf '#[allow(dead_code)]\nfn canary_draw() -> u64 {\n    42\n}\nmod canary_unit {\n    use rand::random as canary_draw;\n    #[test]\n    fn canary_check() {\n        let canary_value: u64 = canary_draw();\n        let _ = canary_value;\n    }\n}\n' > "$CAN/rnd-modfn/tests/canary_child_module.rs"
run C202 canary-unseeded-random-child-module-vs-root-fn fail 'tests/canary_child_module.rs:9: ' "$CAN/rnd-modfn" seeded_rng_gate "$CAN/rnd-modfn"
# C203 (Codex P2 on #102): a parent RNG name re-imported under a raw alias (`use super::draw as r#gen;`)
mk rnd-supraw; mkdir -p "$CAN/rnd-supraw/tests"; printf 'use rand::random as canary_draw;\nmod canary_unit {\n    use super::canary_draw as r#canary_gen;\n    #[test]\n    fn canary_check() {\n        let _: u64 = r#canary_gen();\n    }\n}\n' > "$CAN/rnd-supraw/tests/canary_super_raw.rs"
run C203 canary-unseeded-random-super-raw-alias fail 'tests/canary_super_raw.rs:6: ' "$CAN/rnd-supraw" seeded_rng_gate "$CAN/rnd-supraw"
# C204 (Codex P2 on #102): a comment beside the include! path does not hide the included file
mk rnd-inccom; printf '\n#[cfg(test)]\nmod canary_shared {\n    include!(/* shared checks */ "../canary_checks.inc");\n}\n' >> "$CAN/rnd-inccom/src/lib.rs"; printf 'fn canary_helper() -> u64 {\n    rand::random()\n}\n#[test]\nfn canary_check() {\n    let _ = canary_helper();\n}\n' > "$CAN/rnd-inccom/canary_checks.inc"
run C204 canary-unseeded-random-include-with-comment fail 'canary_checks.inc:2: ' "$CAN/rnd-inccom" seeded_rng_gate "$CAN/rnd-inccom"
# C205 (Codex P2 on #102): the crate renamed to a raw identifier (`use rand as r#gen;`)
mk rnd-rawcrate; mkdir -p "$CAN/rnd-rawcrate/tests"; printf 'use rand as r#canary_gen;\n#[test]\nfn canary_check() {\n    let _: u64 = r#canary_gen::random();\n}\n' > "$CAN/rnd-rawcrate/tests/canary_raw_crate.rs"
run C205 canary-unseeded-random-raw-crate-alias fail 'tests/canary_raw_crate.rs:4: ' "$CAN/rnd-rawcrate" seeded_rng_gate "$CAN/rnd-rawcrate"
# C206 (Codex P2 on #102): a nested turbofish on an imported RNG function
mk rnd-nestturbo; mkdir -p "$CAN/rnd-nestturbo/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_check() {\n    let _ = canary_draw::<Option<u64>>();\n}\n' > "$CAN/rnd-nestturbo/tests/canary_nested_turbofish.rs"
run C206 canary-unseeded-random-nested-turbofish fail 'tests/canary_nested_turbofish.rs:4: ' "$CAN/rnd-nestturbo" seeded_rng_gate "$CAN/rnd-nestturbo"
# C207 (Codex P2 on #102): a cfg-gated item of the same name may be compiled out and shadows nothing
mk rnd-cfgfn; mkdir -p "$CAN/rnd-cfgfn/tests"; printf '#[cfg(canary_never)]\nfn canary_draw() -> u64 {\n    42\n}\n#[cfg(not(canary_never))]\nuse rand::random as canary_draw;\n#[test]\nfn canary_check() {\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-cfgfn/tests/canary_cfg_item.rs"
run C207 canary-unseeded-random-cfg-gated-shadow fail 'tests/canary_cfg_item.rs:9: ' "$CAN/rnd-cfgfn" seeded_rng_gate "$CAN/rnd-cfgfn"
# C208 (Codex P2 on #102): a #[path] module file's own `mod x;` lies beside it, not under its stem
mk rnd-pathkid; mkdir -p "$CAN/rnd-pathkid/src/canary_support"; printf '\n#[cfg(test)]\n#[path = "canary_support/canary_custom.rs"]\nmod canary_unit;\n' >> "$CAN/rnd-pathkid/src/lib.rs"; printf 'mod canary_helper;\n#[test]\nfn canary_check() {\n    let _ = canary_helper::canary_value();\n}\n' > "$CAN/rnd-pathkid/src/canary_support/canary_custom.rs"; printf 'pub fn canary_value() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-pathkid/src/canary_support/canary_helper.rs"
run C208 canary-unseeded-random-path-module-child fail 'src/canary_support/canary_helper.rs:2: ' "$CAN/rnd-pathkid" seeded_rng_gate "$CAN/rnd-pathkid"
# C209 (Codex P2 on #102): an outer item does not shadow a more local RNG import of the same name
mk rnd-innerimp; mkdir -p "$CAN/rnd-innerimp/tests"; printf '#[allow(dead_code)]\nfn canary_draw() -> u64 {\n    42\n}\n#[test]\nfn canary_check() {\n    use rand::random as canary_draw;\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-innerimp/tests/canary_inner_import.rs"
run C209 canary-unseeded-random-inner-import fail 'tests/canary_inner_import.rs:8: ' "$CAN/rnd-innerimp" seeded_rng_gate "$CAN/rnd-innerimp"
# C210 (Codex P2 on #102): `mod r#type;` loads type.rs with its test context
mk rnd-rawmod; printf '\n#[cfg(test)]\nmod r#type;\n' >> "$CAN/rnd-rawmod/src/lib.rs"; printf 'fn canary_value() -> u64 {\n    rand::random()\n}\n#[test]\nfn canary_check() {\n    let _ = canary_value();\n}\n' > "$CAN/rnd-rawmod/src/type.rs"
run C210 canary-unseeded-random-raw-module fail 'src/type.rs:2: ' "$CAN/rnd-rawmod" seeded_rng_gate "$CAN/rnd-rawmod"
# C211 (Codex P2 on #102): a [lib] with harness = false runs src/lib.rs itself as its test (S1f)
mk rnd-libnoh; printf '\n[lib]\nharness = false\n' >> "$CAN/rnd-libnoh/Cargo.toml"; printf '\npub fn main() {\n    let _: u64 = rand::random();\n}\n' >> "$CAN/rnd-libnoh/src/lib.rs"
run C211 canary-unseeded-random-harness-free-lib fail 'src/lib.rs:' "$CAN/rnd-libnoh" seeded_rng_gate "$CAN/rnd-libnoh"
# C212 (Codex P2 on #102): a raw identifier in a qualified call, rand::r#random()
mk rnd-rawqual; mkdir -p "$CAN/rnd-rawqual/tests"; printf '#[test]\nfn canary_check() {\n    let _: u64 = rand::r#random();\n}\n' > "$CAN/rnd-rawqual/tests/canary_raw_path.rs"
run C212 canary-unseeded-random-raw-qualified fail 'tests/canary_raw_path.rs:3: ' "$CAN/rnd-rawqual" seeded_rng_gate "$CAN/rnd-rawqual"
# C213 (Codex P2 on #102): a #[path] module file that sorts before lib.rs still owns its children's directory
mk rnd-pathorder; printf '\n#[path = "a_custom.rs"]\nmod canary_custom;\n' >> "$CAN/rnd-pathorder/src/lib.rs"; printf '#[cfg(test)]\nmod canary_helper;\n' > "$CAN/rnd-pathorder/src/a_custom.rs"; printf 'pub fn canary_value() -> u64 {\n    rand::random()\n}\n#[test]\nfn canary_check() {\n    let _ = canary_value();\n}\n' > "$CAN/rnd-pathorder/src/canary_helper.rs"
run C213 canary-unseeded-random-path-module-order fail 'src/canary_helper.rs:2: ' "$CAN/rnd-pathorder" seeded_rng_gate "$CAN/rnd-pathorder"
# C214 (Codex P2 on #102): a cfg-gated let may be compiled out and shadows nothing
mk rnd-cfglet; mkdir -p "$CAN/rnd-cfglet/tests"; printf 'use rand::random as canary_draw;\n#[test]\nfn canary_check() {\n    #[cfg(canary_never)]\n    let canary_draw = || 42u64;\n    let _: u64 = canary_draw();\n}\n' > "$CAN/rnd-cfglet/tests/canary_cfg_let.rs"
run C214 canary-unseeded-random-cfg-gated-let fail 'tests/canary_cfg_let.rs:6: ' "$CAN/rnd-cfglet" seeded_rng_gate "$CAN/rnd-cfglet"
# C215 (Codex P2 on #102): a leading group re-imports a parent RNG name: use {super::draw as sample};
mk rnd-supgrp; mkdir -p "$CAN/rnd-supgrp/tests"; printf 'use rand::random as canary_draw;\nmod canary_unit {\n    use {super::canary_draw as canary_sample};\n    #[test]\n    fn canary_check() {\n        let _: u64 = canary_sample();\n    }\n}\n' > "$CAN/rnd-supgrp/tests/canary_super_group.rs"
run C215 canary-unseeded-random-super-leading-group fail 'tests/canary_super_group.rs:6: ' "$CAN/rnd-supgrp" seeded_rng_gate "$CAN/rnd-supgrp"
# C216 (Codex P2 on #102): a typed Default::default() builds the thread-local RNG
mk rnd-typeddef; mkdir -p "$CAN/rnd-typeddef/tests"; printf '#[test]\nfn canary_check() {\n    let mut r: rand::rngs::ThreadRng = Default::default();\n    let _ = rand::RngCore::next_u64(&mut r);\n}\n' > "$CAN/rnd-typeddef/tests/canary_typed_default.rs"
run C216 canary-unseeded-random-typed-default fail 'tests/canary_typed_default.rs:3: ' "$CAN/rnd-typeddef" seeded_rng_gate "$CAN/rnd-typeddef"
# C217 (Codex P2 on #102): a local of the same name does not shadow the qualified rand::thread_rng()
mk rnd-qualshadow; mkdir -p "$CAN/rnd-qualshadow/tests"; printf '#[test]\nfn canary_check() {\n    let thread_rng = || 42u64;\n    assert_eq!(thread_rng(), 42);\n    let _ = rand::thread_rng();\n}\n' > "$CAN/rnd-qualshadow/tests/canary_qualified_shadow.rs"
run C217 canary-unseeded-random-qualified-vs-local fail 'tests/canary_qualified_shadow.rs:5: ' "$CAN/rnd-qualshadow" seeded_rng_gate "$CAN/rnd-qualshadow"
# C218 (Codex P2 on #102): every `self as` alias of one group renames the crate
mk rnd-twoself; mkdir -p "$CAN/rnd-twoself/tests"; printf '#[allow(unused_imports)]\nuse rand::{self as canary_first, self as canary_second};\n#[test]\nfn canary_check() {\n    let _: u64 = canary_second::random();\n}\n' > "$CAN/rnd-twoself/tests/canary_two_self.rs"
run C218 canary-unseeded-random-second-crate-alias fail 'tests/canary_two_self.rs:5: ' "$CAN/rnd-twoself" seeded_rng_gate "$CAN/rnd-twoself"
# C219 (Codex P2 on #102): a parent's renamed crate re-imported through super:: keeps its RNG functions
mk rnd-supcrate; mkdir -p "$CAN/rnd-supcrate/tests"; printf 'use rand as canary_source;\nmod canary_unit {\n    use super::canary_source as canary_entropy;\n    #[test]\n    fn canary_check() {\n        let _: u64 = canary_entropy::random();\n    }\n}\n' > "$CAN/rnd-supcrate/tests/canary_super_crate.rs"
run C219 canary-unseeded-random-super-crate-alias fail 'tests/canary_super_crate.rs:6: ' "$CAN/rnd-supcrate" seeded_rng_gate "$CAN/rnd-supcrate"
# C220 (Codex P2 on #102): `cargo test --all-targets` (S1f) runs a harness-free example even with the default test = false
mk rnd-exdeflt; mkdir -p "$CAN/rnd-exdeflt/examples"; printf '\n[[example]]\nname = "canary_default_test"\nharness = false\n' >> "$CAN/rnd-exdeflt/Cargo.toml"; printf 'fn main() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-exdeflt/examples/canary_default_test.rs"
run C220 canary-unseeded-random-harness-free-example-default fail 'examples/canary_default_test.rs:2: ' "$CAN/rnd-exdeflt" seeded_rng_gate "$CAN/rnd-exdeflt"
# C221 (Codex P2 on #102): use super::super::draw reaches the grandparent's RNG import past a parent that has none
mk rnd-supsup; mkdir -p "$CAN/rnd-supsup/tests"; printf 'use rand::random as canary_draw;\nmod canary_mid {\n    mod canary_unit {\n        use super::super::canary_draw as canary_sample;\n        #[test]\n        fn canary_check() {\n            let _: u64 = canary_sample();\n        }\n    }\n}\n' > "$CAN/rnd-supsup/tests/canary_super_super.rs"
run C221 canary-unseeded-random-grandparent-reimport fail 'tests/canary_super_super.rs:7: ' "$CAN/rnd-supsup" seeded_rng_gate "$CAN/rnd-supsup"
# C222 (Codex P2 on #102): use super::super:: across module files reaches lib.rs's RNG import
mk rnd-ssfile; mkdir -p "$CAN/rnd-ssfile/src/canary_unit"; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_draw;\n#[cfg(test)]\nmod canary_unit;\n' >> "$CAN/rnd-ssfile/src/lib.rs"; printf 'mod canary_nested;\n' > "$CAN/rnd-ssfile/src/canary_unit.rs"; printf 'use super::super::canary_draw as canary_sample;\n#[test]\nfn canary_check() {\n    let _: u64 = canary_sample();\n}\n' > "$CAN/rnd-ssfile/src/canary_unit/canary_nested.rs"
run C222 canary-unseeded-random-grandparent-across-files fail 'src/canary_unit/canary_nested.rs:4: ' "$CAN/rnd-ssfile" seeded_rng_gate "$CAN/rnd-ssfile"
# C223 (Codex P2 on #102): an entropy constructor taken as a function value still seeds from the OS
mk rnd-entval; mkdir -p "$CAN/rnd-entval/tests"; printf 'use rand::SeedableRng;\n#[test]\nfn canary_check() {\n    let make = rand::rngs::StdRng::from_entropy;\n    let _rng = make();\n}\n' > "$CAN/rnd-entval/tests/canary_entropy_value.rs"
run C223 canary-unseeded-random-entropy-constructor-value fail 'tests/canary_entropy_value.rs:4: ' "$CAN/rnd-entval" seeded_rng_gate "$CAN/rnd-entval"
# C224 (Codex P2 on #102): `extern crate rand as entropy;` at the crate root reaches child modules (extern prelude)
mk rnd-xprelude; mkdir -p "$CAN/rnd-xprelude/tests"; printf 'extern crate rand as canary_entropy;\nmod canary_unit {\n    #[test]\n    fn canary_check() {\n        let _: u64 = canary_entropy::random();\n    }\n}\n' > "$CAN/rnd-xprelude/tests/canary_extern_prelude.rs"
run C224 canary-unseeded-random-extern-prelude-alias fail 'tests/canary_extern_prelude.rs:5: ' "$CAN/rnd-xprelude" seeded_rng_gate "$CAN/rnd-xprelude"
# C225 (Codex P2 on #102): an included `use super::super::draw` reaches the ancestors of the include! site's module
mk rnd-incsupsup; mkdir -p "$CAN/rnd-incsupsup/tests"; printf 'use rand::random as canary_draw;\nmod canary_unit {\n    mod canary_nested {\n        include!("canary_shared.inc");\n    }\n}\n' > "$CAN/rnd-incsupsup/tests/canary_include_super.rs"; printf 'use super::super::canary_draw as canary_sample;\n#[test]\nfn canary_check() {\n    let _: u64 = canary_sample();\n}\n' > "$CAN/rnd-incsupsup/tests/canary_shared.inc"
run C225 canary-unseeded-random-include-grandparent fail 'tests/canary_shared.inc:4: ' "$CAN/rnd-incsupsup" seeded_rng_gate "$CAN/rnd-incsupsup"
# C226 (Codex P2 on #102): a direct super::super::draw() reaches the grandparent's RNG import
mk rnd-supsupq; mkdir -p "$CAN/rnd-supsupq/tests"; printf '#[allow(unused_imports)]\nuse rand::random as canary_draw;\nmod canary_mid {\n    mod canary_unit {\n        #[test]\n        fn canary_check() {\n            let _: u64 = super::super::canary_draw();\n        }\n    }\n}\n' > "$CAN/rnd-supsupq/tests/canary_super_super_call.rs"
run C226 canary-unseeded-random-grandparent-qualified-call fail 'tests/canary_super_super_call.rs:7: ' "$CAN/rnd-supsupq" seeded_rng_gate "$CAN/rnd-supsupq"
# C227 (Codex P2 on #102): a grouped ancestor path `use super::{super::draw as sample};` is flattened before its depth
mk rnd-supgrp2; mkdir -p "$CAN/rnd-supgrp2/tests"; printf 'use rand::random as canary_draw;\nmod canary_mid {\n    mod canary_unit {\n        use super::{super::canary_draw as canary_sample};\n        #[test]\n        fn canary_check() {\n            let _: u64 = canary_sample();\n        }\n    }\n}\n' > "$CAN/rnd-supgrp2/tests/canary_super_group_depth.rs"
run C227 canary-unseeded-random-grouped-ancestor-path fail 'tests/canary_super_group_depth.rs:7: ' "$CAN/rnd-supgrp2" seeded_rng_gate "$CAN/rnd-supgrp2"
# C228 (Codex P2 on #102): a grouped ancestor glob `use super::{super::*};` is flattened before its depth
mk rnd-supgrpglob; mkdir -p "$CAN/rnd-supgrpglob/tests"; printf 'use rand::random as canary_draw;\nmod canary_mid {\n    mod canary_unit {\n        use super::{super::*};\n        #[test]\n        fn canary_check() {\n            let _: u64 = canary_draw();\n        }\n    }\n}\n' > "$CAN/rnd-supgrpglob/tests/canary_super_group_glob.rs"
run C228 canary-unseeded-random-grouped-ancestor-glob fail 'tests/canary_super_group_glob.rs:7: ' "$CAN/rnd-supgrpglob" seeded_rng_gate "$CAN/rnd-supgrpglob"
# C229 (Codex P2 on #102): a root `mod rand` does not reach a child module, where rand:: is the crate again
mk rnd-modchild; mkdir -p "$CAN/rnd-modchild/tests"; printf '#[allow(dead_code)]\nmod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\nmod canary_unit {\n    #[test]\n    fn canary_check() {\n        let _: u64 = rand::random();\n    }\n}\n' > "$CAN/rnd-modchild/tests/canary_mod_child.rs"
run C229 canary-unseeded-random-shadow-not-inherited fail 'tests/canary_mod_child.rs:10: ' "$CAN/rnd-modchild" seeded_rng_gate "$CAN/rnd-modchild"
# C230 (Codex P2 on #102): a function-local `use rand as entropy;` hides an outer `mod entropy` again
mk rnd-locimp; mkdir -p "$CAN/rnd-locimp/tests"; printf '#[allow(dead_code)]\nmod entropy {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    use rand as entropy;\n    let _: u64 = entropy::random();\n}\n' > "$CAN/rnd-locimp/tests/canary_local_import.rs"
run C230 canary-unseeded-random-local-import-over-module fail 'tests/canary_local_import.rs:10: ' "$CAN/rnd-locimp" seeded_rng_gate "$CAN/rnd-locimp"
# C231 (Codex P2 on #102): `::entropy::random()` through `extern crate rand as entropy;` is the RNG crate's path
mk rnd-absext; mkdir -p "$CAN/rnd-absext/tests"; printf 'extern crate rand as entropy;\n#[test]\nfn canary_check() {\n    let _: u64 = ::entropy::random();\n}\n' > "$CAN/rnd-absext/tests/canary_abs_extern.rs"
run C231 canary-unseeded-random-absolute-extern-alias fail 'tests/canary_abs_extern.rs:4: ' "$CAN/rnd-absext" seeded_rng_gate "$CAN/rnd-absext"
# C232 (Codex P2 on #102): `use rand as entropy; use entropy::random as draw;` imports from the crate through its alias
mk rnd-aliasreimp; mkdir -p "$CAN/rnd-aliasreimp/tests"; printf 'use rand as entropy;\nuse entropy::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-aliasreimp/tests/canary_alias_reimport.rs"
run C232 canary-unseeded-random-crate-alias-reimport fail 'tests/canary_alias_reimport.rs:5: ' "$CAN/rnd-aliasreimp" seeded_rng_gate "$CAN/rnd-aliasreimp"
# C233 (Codex P2 on #102): an import inside an included expression beats a module shadow at the include! site
mk rnd-increbind; mkdir -p "$CAN/rnd-increbind/tests"; printf '#[allow(unused_imports)]\nuse rand as entropy;\n#[test]\nfn canary_check() {\n    #[allow(dead_code)]\n    mod entropy {\n        pub fn random() -> u64 {\n            42\n        }\n    }\n    let _: u64 = include!("canary_rebind.inc");\n}\n' > "$CAN/rnd-increbind/tests/canary_inc_rebind.rs"; printf '{\n    use ::rand as entropy;\n    entropy::random()\n}\n' > "$CAN/rnd-increbind/tests/canary_rebind.inc"
run C233 canary-unseeded-random-include-rebinds-shadow fail 'tests/canary_rebind.inc:3: ' "$CAN/rnd-increbind" seeded_rng_gate "$CAN/rnd-increbind"
# C234 (Codex P2 on #102): a function-local `use entropy::random as draw;` through a local crate alias is no shadow
mk rnd-fnalias; mkdir -p "$CAN/rnd-fnalias/tests"; printf '#[test]\nfn canary_check() {\n    use rand as entropy;\n    use entropy::random as draw;\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-fnalias/tests/canary_fn_alias.rs"
run C234 canary-unseeded-random-fn-local-crate-alias fail 'tests/canary_fn_alias.rs:5: ' "$CAN/rnd-fnalias" seeded_rng_gate "$CAN/rnd-fnalias"
# C235 (Codex P2 on #102): an includer's `mod rand` does not reach a child module of the included text
mk rnd-incchild; mkdir -p "$CAN/rnd-incchild/tests"; printf '#[allow(dead_code)]\nmod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\ninclude!("canary_child.inc");\n' > "$CAN/rnd-incchild/tests/canary_inc_child.rs"; printf 'mod unit {\n    #[test]\n    fn canary_check() {\n        let _: u64 = rand::random();\n    }\n}\n' > "$CAN/rnd-incchild/tests/canary_child.inc"
run C235 canary-unseeded-random-include-child-module fail 'tests/canary_child.inc:4: ' "$CAN/rnd-incchild" seeded_rng_gate "$CAN/rnd-incchild"
# C236 (Codex P2 on #102): `use rand::{self as entropy};` is a crate alias for re-imports too
mk rnd-selfalias; mkdir -p "$CAN/rnd-selfalias/tests"; printf 'use rand::{self as entropy};\nuse entropy::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-selfalias/tests/canary_self_alias.rs"
run C236 canary-unseeded-random-grouped-crate-alias fail 'tests/canary_self_alias.rs:5: ' "$CAN/rnd-selfalias" seeded_rng_gate "$CAN/rnd-selfalias"
# C237 (Codex P2 on #102): chained crate aliases `use rand as entropy; use entropy as source;`
mk rnd-chainalias; mkdir -p "$CAN/rnd-chainalias/tests"; printf 'use rand as entropy;\nuse entropy as source;\nuse source::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-chainalias/tests/canary_chain_alias.rs"
run C237 canary-unseeded-random-chained-crate-alias fail 'tests/canary_chain_alias.rs:6: ' "$CAN/rnd-chainalias" seeded_rng_gate "$CAN/rnd-chainalias"
# C238 (Codex P2 on #102): `<fastrand::Rng as Default>::default()` is the unseeded constructor
mk rnd-fastdef; mkdir -p "$CAN/rnd-fastdef/tests"; printf '#[test]\nfn canary_check() {\n    let mut rng = <fastrand::Rng as Default>::default();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-fastdef/tests/canary_fast_default.rs"
run C238 canary-unseeded-fastrand-trait-default fail 'tests/canary_fast_default.rs:3: ' "$CAN/rnd-fastdef" seeded_rng_gate "$CAN/rnd-fastdef"
# C239 (Codex P2 on #102): `let r: fastrand::Rng = Default::default();` is the unseeded constructor
mk rnd-fasttyped; mkdir -p "$CAN/rnd-fasttyped/tests"; printf '#[test]\nfn canary_check() {\n    let mut rng: fastrand::Rng = Default::default();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-fasttyped/tests/canary_fast_typed.rs"
run C239 canary-unseeded-fastrand-typed-default fail 'tests/canary_fast_typed.rs:3: ' "$CAN/rnd-fasttyped" seeded_rng_gate "$CAN/rnd-fasttyped"
# C240 (Codex P2 on #102): `use rand as entropy; use entropy as source;` then `source::random()`
mk rnd-chainpath; mkdir -p "$CAN/rnd-chainpath/tests"; printf 'use rand as entropy;\nuse entropy as source;\n#[test]\nfn canary_check() {\n    let _: u64 = source::random();\n}\n' > "$CAN/rnd-chainpath/tests/canary_chain_path.rs"
run C240 canary-unseeded-random-chained-alias-path fail 'tests/canary_chain_path.rs:5: ' "$CAN/rnd-chainpath" seeded_rng_gate "$CAN/rnd-chainpath"
# C241 (Codex P2 on #102): `# /* note */ [test]` is a test attribute too
mk rnd-attrcmt; printf '\n# /* explanation */ [test]\nfn canary_attr_comment() {\n    let _: u64 = rand::random();\n}\n' >> "$CAN/rnd-attrcmt/src/lib.rs"
run C241 canary-unseeded-random-commented-attribute fail 'src/lib.rs:.*rand::random' "$CAN/rnd-attrcmt" seeded_rng_gate "$CAN/rnd-attrcmt"
# C242 (Codex P2 on #102): chained crate aliases in reverse declaration order
mk rnd-revchain; mkdir -p "$CAN/rnd-revchain/tests"; printf 'use source::random as draw;\nuse entropy as source;\nuse rand as entropy;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-revchain/tests/canary_rev_chain.rs"
run C242 canary-unseeded-random-reverse-alias-chain fail 'tests/canary_rev_chain.rs:6: ' "$CAN/rnd-revchain" seeded_rng_gate "$CAN/rnd-revchain"
# C243 (Codex P2 on #102): an imported fastrand Rng built by Default::default(), renamed or not
mk rnd-fastimpdef; mkdir -p "$CAN/rnd-fastimpdef/tests"; printf 'use fastrand::Rng as LocalRng;\n#[test]\nfn canary_check() {\n    let mut rng: LocalRng = Default::default();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-fastimpdef/tests/canary_fast_imp_default.rs"
run C243 canary-unseeded-fastrand-imported-default fail 'tests/canary_fast_imp_default.rs:4: ' "$CAN/rnd-fastimpdef" seeded_rng_gate "$CAN/rnd-fastimpdef"
# C244 (Codex P2 on #102): `<Rng as Default>::default()` through the imported type
mk rnd-fastimpas; mkdir -p "$CAN/rnd-fastimpas/tests"; printf 'use fastrand::Rng;\n#[test]\nfn canary_check() {\n    let mut rng = <Rng as Default>::default();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-fastimpas/tests/canary_fast_imp_as.rs"
run C244 canary-unseeded-fastrand-imported-as-default fail 'tests/canary_fast_imp_as.rs:4: ' "$CAN/rnd-fastimpas" seeded_rng_gate "$CAN/rnd-fastimpas"
# C245 (Codex P2 on #102): a compiled-out `mod rand` does not turn `use rand::random as draw;` into a local import
mk rnd-cfgmodimp; mkdir -p "$CAN/rnd-cfgmodimp/tests"; printf '#[cfg(not(test))]\nmod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\nuse rand::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-cfgmodimp/tests/canary_cfg_mod_import.rs"
run C245 canary-unseeded-random-cfg-module-import fail 'tests/canary_cfg_mod_import.rs:10: ' "$CAN/rnd-cfgmodimp" seeded_rng_gate "$CAN/rnd-cfgmodimp"
# C246 (Codex P2 on #102): a root `mod rand` does not reach a child module's `use rand::random as draw;`
mk rnd-childmodimp; mkdir -p "$CAN/rnd-childmodimp/tests"; printf 'mod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\nmod inner {\n    use rand::random as draw;\n    #[test]\n    fn canary_check() {\n        let _: u64 = draw();\n    }\n}\n' > "$CAN/rnd-childmodimp/tests/canary_child_mod_import.rs"
run C246 canary-unseeded-random-child-module-import fail 'tests/canary_child_mod_import.rs:10: ' "$CAN/rnd-childmodimp" seeded_rng_gate "$CAN/rnd-childmodimp"
# C247 (Codex P2 on #102): a renamed ThreadRng built by a type-directed Default::default()
mk rnd-threadalias; mkdir -p "$CAN/rnd-threadalias/tests"; printf 'use rand::{rngs::ThreadRng as Local, RngCore};\n#[test]\nfn canary_check() {\n    let mut rng: Local = Default::default();\n    let _ = rng.next_u64();\n}\n' > "$CAN/rnd-threadalias/tests/canary_thread_alias_default.rs"
run C247 canary-unseeded-random-threadrng-alias-default fail 'tests/canary_thread_alias_default.rs:4: ' "$CAN/rnd-threadalias" seeded_rng_gate "$CAN/rnd-threadalias"
# C248 (Codex P2 on #102): a compiled-out `use crate::fixed as entropy;` does not hide the outer RNG alias
mk rnd-cfgalias; mkdir -p "$CAN/rnd-cfgalias/tests"; printf 'use rand as entropy;\nmod fixed {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    #[cfg(not(test))]\n    use crate::fixed as entropy;\n    use entropy::random as draw;\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-cfgalias/tests/canary_cfg_alias.rs"
run C248 canary-unseeded-random-cfg-alias-shadow fail 'tests/canary_cfg_alias.rs:12: ' "$CAN/rnd-cfgalias" seeded_rng_gate "$CAN/rnd-cfgalias"
# C249 (Codex P2 on #102): `#[cfg(all(test))]` and `#[cfg_attr(test, ..)]` leave an RNG alias active
mk rnd-cfgalltest; mkdir -p "$CAN/rnd-cfgalltest/tests"; printf '#[cfg(all(test))]\nuse rand as entropy;\nuse entropy::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-cfgalltest/tests/canary_cfg_all.rs"
run C249 canary-unseeded-random-cfg-all-test-alias fail 'tests/canary_cfg_all.rs:6: ' "$CAN/rnd-cfgalltest" seeded_rng_gate "$CAN/rnd-cfgalltest"
mk rnd-cfgattralias; mkdir -p "$CAN/rnd-cfgattralias/tests"; printf '#[cfg_attr(test, allow(unused_imports))]\nuse rand as entropy;\nuse entropy::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-cfgattralias/tests/canary_cfg_attr_alias.rs"
run C250 canary-unseeded-random-cfg-attr-alias fail 'tests/canary_cfg_attr_alias.rs:6: ' "$CAN/rnd-cfgattralias" seeded_rng_gate "$CAN/rnd-cfgattralias"
# C251 (Codex P2 on #102): an unrenamed imported ThreadRng built by <ThreadRng as std::default::Default>::default()
mk rnd-threadimpdef; mkdir -p "$CAN/rnd-threadimpdef/tests"; printf 'use rand::rngs::ThreadRng;\nuse rand::RngCore;\n#[test]\nfn canary_check() {\n    let mut rng = <ThreadRng as std::default::Default>::default();\n    let _ = rng.next_u64();\n}\n' > "$CAN/rnd-threadimpdef/tests/canary_thread_imp_default.rs"
run C251 canary-unseeded-random-threadrng-import-default fail 'tests/canary_thread_imp_default.rs:5: ' "$CAN/rnd-threadimpdef" seeded_rng_gate "$CAN/rnd-threadimpdef"
# C252 (Codex P2 on #102): a cfg_attr that applies a false cfg compiles the hiding import out
mk rnd-cfgattroff; mkdir -p "$CAN/rnd-cfgattroff/tests"; printf 'use rand as entropy;\nmod fixed {\n    pub fn random() -> u64 {\n        4\n    }\n}\n#[test]\nfn canary_check() {\n    #[cfg_attr(test, cfg(not(test)))]\n    use crate::fixed as entropy;\n    use entropy::random as draw;\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-cfgattroff/tests/canary_cfg_attr_off.rs"
run C252 canary-unseeded-random-cfg-attr-off fail 'tests/canary_cfg_attr_off.rs:12: ' "$CAN/rnd-cfgattroff" seeded_rng_gate "$CAN/rnd-cfgattroff"
# C253 (Codex P2 on #102): an item imported through a parent module's crate alias
mk rnd-superaliasitem; mkdir -p "$CAN/rnd-superaliasitem/tests"; printf 'use rand as entropy;\nmod inner {\n    use super::entropy::random as draw;\n    #[test]\n    fn canary_check() {\n        let _: u64 = draw();\n    }\n}\n' > "$CAN/rnd-superaliasitem/tests/canary_super_alias_item.rs"
run C253 canary-unseeded-random-super-alias-item fail 'tests/canary_super_alias_item.rs:6: ' "$CAN/rnd-superaliasitem" seeded_rng_gate "$CAN/rnd-superaliasitem"
# C254 (Codex P2 on #102): an included file re-imports an RNG item through the includer's crate alias
mk rnd-incalias; mkdir -p "$CAN/rnd-incalias/tests"; printf 'use entropy::random as draw;\n' > "$CAN/rnd-incalias/tests/rng_imports.inc"; printf 'use rand as entropy;\ninclude!("rng_imports.inc");\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-incalias/tests/canary_include_alias.rs"
run C254 canary-unseeded-random-include-alias fail 'tests/canary_include_alias.rs:5: ' "$CAN/rnd-incalias" seeded_rng_gate "$CAN/rnd-incalias"
# C255 (Codex P2 on #102): an include inside an inline module sees the module's crate alias
mk rnd-incmodalias; mkdir -p "$CAN/rnd-incmodalias/tests"; printf 'use entropy::random as draw;\n' > "$CAN/rnd-incmodalias/tests/imports.inc"; printf 'mod unit {\n    use rand as entropy;\n    include!("imports.inc");\n    #[test]\n    fn canary_check() {\n        let _: u64 = draw();\n    }\n}\n' > "$CAN/rnd-incmodalias/tests/canary_include_mod_alias.rs"
run C255 canary-unseeded-random-include-mod-alias fail 'tests/canary_include_mod_alias.rs:6: ' "$CAN/rnd-incmodalias" seeded_rng_gate "$CAN/rnd-incmodalias"
# C256 (Codex P2 on #102): the includer imports through a crate alias the included file declares
mk rnd-increvalias; mkdir -p "$CAN/rnd-increvalias/tests"; printf 'use rand as entropy;\n' > "$CAN/rnd-increvalias/tests/alias.inc"; printf 'include!("alias.inc");\nuse entropy::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-increvalias/tests/canary_include_rev_alias.rs"
run C256 canary-unseeded-random-include-reverse-alias fail 'tests/canary_include_rev_alias.rs:5: ' "$CAN/rnd-increvalias" seeded_rng_gate "$CAN/rnd-increvalias"
# C257 (Codex P2 on #102): a sibling include declares the crate alias another include imports through
mk rnd-incsibling; mkdir -p "$CAN/rnd-incsibling/tests"; printf 'use rand as entropy;\n' > "$CAN/rnd-incsibling/tests/alias.inc"; printf 'use entropy::random as draw;\n' > "$CAN/rnd-incsibling/tests/imports.inc"; printf 'include!("alias.inc");\ninclude!("imports.inc");\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-incsibling/tests/canary_include_sibling.rs"
run C257 canary-unseeded-random-include-sibling fail 'tests/canary_include_sibling.rs:5: ' "$CAN/rnd-incsibling" seeded_rng_gate "$CAN/rnd-incsibling"
# C258 (Codex P2 on #102): the crate alias comes from a file the included file includes
mk rnd-incnested; mkdir -p "$CAN/rnd-incnested/tests"; printf 'use rand as entropy;\n' > "$CAN/rnd-incnested/tests/alias.inc"; printf 'include!("alias.inc");\n' > "$CAN/rnd-incnested/tests/outer.inc"; printf 'include!("outer.inc");\nuse entropy::random as draw;\n#[test]\nfn canary_check() {\n    let _: u64 = draw();\n}\n' > "$CAN/rnd-incnested/tests/canary_include_nested_alias.rs"
run C258 canary-unseeded-random-include-nested-alias fail 'tests/canary_include_nested_alias.rs:5: ' "$CAN/rnd-incnested" seeded_rng_gate "$CAN/rnd-incnested"
# C259 (Codex P2 on #102): an entropy constructor behind a renamed RNG type
mk rnd-renamedctor; mkdir -p "$CAN/rnd-renamedctor/tests"; printf 'use rand::{rngs::StdRng as Generator, SeedableRng};\n#[test]\nfn canary_check() {\n    let _rng = Generator::from_os_rng();\n}\n' > "$CAN/rnd-renamedctor/tests/canary_renamed_ctor.rs"
run C259 canary-unseeded-random-renamed-type-ctor fail 'tests/canary_renamed_ctor.rs:4: ' "$CAN/rnd-renamedctor" seeded_rng_gate "$CAN/rnd-renamedctor"
# C260 (Codex P2 on #102): an RNG type named through a type alias keeps its unseeded constructors
mk rnd-typealias; mkdir -p "$CAN/rnd-typealias/tests"; printf 'type Generator = fastrand::Rng;\n#[test]\nfn canary_check() {\n    let mut rng = Generator::new();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-typealias/tests/canary_type_alias.rs"
run C260 canary-unseeded-random-type-alias fail 'tests/canary_type_alias.rs:4: ' "$CAN/rnd-typealias" seeded_rng_gate "$CAN/rnd-typealias"
# C261 (Codex P2 on #102): a fastrand draw before the thread-local seed is still unseeded
mk rnd-seedlate; mkdir -p "$CAN/rnd-seedlate/tests"; printf '#[test]\nfn canary_check() {\n    let _ = fastrand::u32(..);\n    fastrand::seed(7);\n}\n' > "$CAN/rnd-seedlate/tests/canary_seed_late.rs"
run C261 canary-unseeded-random-seed-after-draw fail 'tests/canary_seed_late.rs:3: ' "$CAN/rnd-seedlate" seeded_rng_gate "$CAN/rnd-seedlate"
# C262 (Codex P2 on #102): a seed call that never runs (dead branch, uncalled closure) seeds nothing
mk rnd-seeddead; mkdir -p "$CAN/rnd-seeddead/tests"; printf '#[test]\nfn canary_check() {\n    if false {\n        fastrand::seed(7);\n    }\n    let _f = || fastrand::seed(7);\n    let _ = fastrand::u32(..);\n}\n' > "$CAN/rnd-seeddead/tests/canary_seed_dead.rs"
run C262 canary-unseeded-random-dead-seed fail 'tests/canary_seed_dead.rs:7: ' "$CAN/rnd-seeddead" seeded_rng_gate "$CAN/rnd-seeddead"
# C263 (Codex P2 on #102): a type alias of an RNG type imported by name
mk rnd-typealiasimp; mkdir -p "$CAN/rnd-typealiasimp/tests"; printf 'use fastrand::Rng;\ntype Generator = Rng;\n#[test]\nfn canary_check() {\n    let mut rng = Generator::new();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-typealiasimp/tests/canary_type_alias_import.rs"
run C263 canary-unseeded-random-type-alias-import fail 'tests/canary_type_alias_import.rs:5: ' "$CAN/rnd-typealiasimp" seeded_rng_gate "$CAN/rnd-typealiasimp"
# C264 (Codex P2 on #102): fastrand's seed is thread-local, a spawned thread's draw is unseeded
mk rnd-seedthread; mkdir -p "$CAN/rnd-seedthread/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    std::thread::spawn(|| fastrand::u64(..)).join().unwrap();\n}\n' > "$CAN/rnd-seedthread/tests/canary_seed_thread.rs"
run C264 canary-unseeded-random-seed-other-thread fail 'tests/canary_seed_thread.rs:4: ' "$CAN/rnd-seedthread" seeded_rng_gate "$CAN/rnd-seedthread"
# C265 (Codex P2 on #102): a fastrand seed does not seed rand's fill
mk rnd-seedrandfill; mkdir -p "$CAN/rnd-seedrandfill/tests"; printf 'use rand::fill;\n#[test]\nfn canary_check() {\n    let mut buf = [0u8; 4];\n    fastrand::seed(7);\n    fill(&mut buf);\n}\n' > "$CAN/rnd-seedrandfill/tests/canary_seed_rand_fill.rs"
run C265 canary-unseeded-random-seed-wrong-crate fail 'tests/canary_seed_rand_fill.rs:6: ' "$CAN/rnd-seedrandfill" seeded_rng_gate "$CAN/rnd-seedrandfill"
# C266 (Codex P2 on #102): a bare seed() that is a local fn seeds nothing
mk rnd-seedlocal; mkdir -p "$CAN/rnd-seedlocal/tests"; printf 'fn seed(_: u64) {}\n#[test]\nfn canary_check() {\n    seed(7);\n    let _ = fastrand::u64(..);\n}\n' > "$CAN/rnd-seedlocal/tests/canary_seed_local_fn.rs"
run C266 canary-unseeded-random-local-seed-fn fail 'tests/canary_seed_local_fn.rs:5: ' "$CAN/rnd-seedlocal" seeded_rng_gate "$CAN/rnd-seedlocal"
# C267 (Codex P2 on #102): an async block may run on a runtime worker, where the seed does not hold
mk rnd-seedasync; mkdir -p "$CAN/rnd-seedasync/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let f = async { fastrand::u64(..) };\n    drop(f);\n}\n' > "$CAN/rnd-seedasync/tests/canary_seed_async.rs"
run C267 canary-unseeded-random-seed-async-block fail 'tests/canary_seed_async.rs:4: ' "$CAN/rnd-seedasync" seeded_rng_gate "$CAN/rnd-seedasync"
# C268 (Codex P2 on #102): a draw in the seed's own argument runs before the seed
mk rnd-seedarg; mkdir -p "$CAN/rnd-seedarg/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(fastrand::u64(..));\n    let _ = fastrand::u64(..);\n}\n' > "$CAN/rnd-seedarg/tests/canary_seed_arg.rs"
run C268 canary-unseeded-random-seed-argument fail 'tests/canary_seed_arg.rs:3: ' "$CAN/rnd-seedarg" seeded_rng_gate "$CAN/rnd-seedarg"
# C269 (Codex P2 on #102): a local binding named seed seeds nothing
mk rnd-seedshadow; mkdir -p "$CAN/rnd-seedshadow/tests"; printf 'use fastrand::{seed, u64};\n#[test]\nfn canary_real() {\n    seed(7);\n    let _ = u64(..);\n}\n#[test]\nfn canary_check() {\n    let seed = |_: u64| ();\n    seed(7);\n    let _ = u64(..);\n}\n' > "$CAN/rnd-seedshadow/tests/canary_seed_shadow.rs"
run C269 canary-unseeded-random-shadowed-seed fail 'tests/canary_seed_shadow.rs:11: ' "$CAN/rnd-seedshadow" seeded_rng_gate "$CAN/rnd-seedshadow"
# C270 (Codex P2 on #102): a module-level no-op fn seed is not fastrand's seed
mk rnd-seedmodfn; mkdir -p "$CAN/rnd-seedmodfn/tests"; printf 'mod real {\n    use fastrand::{seed, u64};\n    #[test]\n    fn canary_real() {\n        seed(7);\n        let _ = u64(..);\n    }\n}\nmod fake {\n    fn seed(_: u64) {}\n    #[test]\n    fn canary_check() {\n        seed(7);\n        let _ = fastrand::u64(..);\n    }\n}\n' > "$CAN/rnd-seedmodfn/tests/canary_seed_mod_fn.rs"
run C270 canary-unseeded-random-module-seed-fn fail 'tests/canary_seed_mod_fn.rs:14: ' "$CAN/rnd-seedmodfn" seeded_rng_gate "$CAN/rnd-seedmodfn"
# C271 (Codex P2 on #102): a Cargo test target stays test code when a compiled-out mod also names it
mk rnd-cfgtarget; mkdir -p "$CAN/rnd-cfgtarget/tests"; printf '#[cfg(not(test))]\n#[path = "other.rs"]\nmod prod;\n#[test]\nfn canary_ok() {}\n' > "$CAN/rnd-cfgtarget/tests/check.rs"; printf '#[test]\nfn canary_check() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-cfgtarget/tests/other.rs"
run C271 canary-unseeded-random-cfg-named-target fail 'tests/other.rs:3: ' "$CAN/rnd-cfgtarget" seeded_rng_gate "$CAN/rnd-cfgtarget"
# C272 (Codex P2 on #102): an angle-bracketed constructor path
mk rnd-anglector; mkdir -p "$CAN/rnd-anglector/tests"; printf 'use fastrand::Rng;\n#[test]\nfn canary_check() {\n    let mut rng = <Rng>::new();\n    let _ = rng.u64(..);\n    let _ = <fastrand::Rng>::new();\n}\n' > "$CAN/rnd-anglector/tests/canary_angle_ctor.rs"
run C272 canary-unseeded-random-angle-ctor fail 'tests/canary_angle_ctor.rs:4: ' "$CAN/rnd-anglector" seeded_rng_gate "$CAN/rnd-anglector"
# C273 (Codex P2 on #102): an .await between seed and draw may resume on another thread
mk rnd-seedawait; mkdir -p "$CAN/rnd-seedawait/tests"; printf 'async fn pause() {}\nasync fn work() -> u64 {\n    fastrand::seed(7);\n    pause().await;\n    fastrand::u64(..)\n}\n#[test]\nfn canary_check() {\n    drop(work());\n}\n' > "$CAN/rnd-seedawait/tests/canary_seed_await.rs"
run C273 canary-unseeded-random-seed-across-await fail 'tests/canary_seed_await.rs:5: ' "$CAN/rnd-seedawait" seeded_rng_gate "$CAN/rnd-seedawait"
# C274 (Codex P2 on #102): a local mod fastrand's seed does not seed the crate
mk rnd-seedlocalmod; mkdir -p "$CAN/rnd-seedlocalmod/tests"; printf 'mod fastrand {\n    pub fn seed(_: u64) {}\n}\n#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let _ = ::fastrand::u64(..);\n}\n' > "$CAN/rnd-seedlocalmod/tests/canary_seed_local_mod.rs"
run C274 canary-unseeded-random-local-mod-seed fail 'tests/canary_seed_local_mod.rs:7: ' "$CAN/rnd-seedlocalmod" seeded_rng_gate "$CAN/rnd-seedlocalmod"
# C275 (Codex P2 on #102): a #[path] attribute with a comment between its tokens
mk rnd-pathcomment; mkdir -p "$CAN/rnd-pathcomment/src"; printf 'pub fn id() {}\n#[cfg(test)]\n# /* module */ [path = "../random.inc"] mod random_tests;\n' > "$CAN/rnd-pathcomment/src/lib.rs"; printf '#[test]\nfn canary_check() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-pathcomment/random.inc"
run C275 canary-unseeded-random-path-attr-comment fail 'random.inc:3: ' "$CAN/rnd-pathcomment" seeded_rng_gate "$CAN/rnd-pathcomment"
# C276 (Codex P2 on #102): a module imported as fastrand does not seed the crate
mk rnd-seedasmod; mkdir -p "$CAN/rnd-seedasmod/tests"; printf 'mod fixed {\n    pub fn seed(_: u64) {}\n}\nuse fixed as fastrand;\n#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let _ = ::fastrand::u64(..);\n}\n' > "$CAN/rnd-seedasmod/tests/canary_seed_as_mod.rs"
run C276 canary-unseeded-random-seed-module-alias fail 'tests/canary_seed_as_mod.rs:8: ' "$CAN/rnd-seedasmod" seeded_rng_gate "$CAN/rnd-seedasmod"
# C277 (Codex P2 on #102): a crate alias that a sibling module rebinds to a local mod
mk rnd-seedaliasmod; mkdir -p "$CAN/rnd-seedaliasmod/tests"; printf 'mod a {\n    #[allow(unused_imports)]\n    use fastrand as f;\n}\nmod b {\n    mod f {\n        pub fn seed(_: u64) {}\n    }\n    #[test]\n    fn canary_check() {\n        f::seed(7);\n        let _ = fastrand::u64(..);\n    }\n}\n' > "$CAN/rnd-seedaliasmod/tests/canary_seed_alias_mod.rs"
run C277 canary-unseeded-random-seed-alias-sibling-mod fail 'tests/canary_seed_alias_mod.rs:12: ' "$CAN/rnd-seedaliasmod" seeded_rng_gate "$CAN/rnd-seedaliasmod"
# C278 (Codex P2 on #102): a type-directed Default::default() inside a block
mk rnd-wrapdefault; mkdir -p "$CAN/rnd-wrapdefault/tests"; printf 'use fastrand::Rng;\n#[test]\nfn canary_check() {\n    let rng: Rng = { Default::default() };\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-wrapdefault/tests/canary_wrap_default.rs"
run C278 canary-unseeded-random-wrapped-default fail 'tests/canary_wrap_default.rs:4: ' "$CAN/rnd-wrapdefault" seeded_rng_gate "$CAN/rnd-wrapdefault"
# C279 (Codex P2 on #102): a seeder name that another use binds to something else
mk rnd-seedotheruse; mkdir -p "$CAN/rnd-seedotheruse/tests"; printf 'mod helper {\n    #[allow(unused_imports)]\n    use fastrand::seed as init;\n}\nuse std::mem::drop as init;\n#[test]\nfn canary_check() {\n    init(7);\n    let _ = fastrand::u64(..);\n}\n' > "$CAN/rnd-seedotheruse/tests/canary_seed_other_use.rs"
run C279 canary-unseeded-random-seed-name-other-use fail 'tests/canary_seed_other_use.rs:9: ' "$CAN/rnd-seedotheruse" seeded_rng_gate "$CAN/rnd-seedotheruse"
# C280 (Codex P2 on #102): fastrand::Rng = { Default::default() }
mk rnd-wrapfqdefault; mkdir -p "$CAN/rnd-wrapfqdefault/tests"; printf '#[test]\nfn canary_check() {\n    let rng: fastrand::Rng = { Default::default() };\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-wrapfqdefault/tests/canary_wrap_fq_default.rs"
run C280 canary-unseeded-random-wrapped-fq-default fail 'tests/canary_wrap_fq_default.rs:3: ' "$CAN/rnd-wrapfqdefault" seeded_rng_gate "$CAN/rnd-wrapfqdefault"
# C281 (Codex P2 on #102): an async closure may run on another thread
mk rnd-asyncclosure; mkdir -p "$CAN/rnd-asyncclosure/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let draw = async || fastrand::u64(..);\n    drop(draw);\n}\n' > "$CAN/rnd-asyncclosure/tests/canary_async_closure.rs"
run C281 canary-unseeded-random-async-closure fail 'tests/canary_async_closure.rs:4: ' "$CAN/rnd-asyncclosure" seeded_rng_gate "$CAN/rnd-asyncclosure"
# C282 (Codex P2 on #102): a borrowed closure may run on another thread
mk rnd-borrowclosure; mkdir -p "$CAN/rnd-borrowclosure/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let draw = &|| fastrand::u64(..);\n    std::thread::scope(|s| {\n        s.spawn(draw).join().unwrap();\n    });\n}\n' > "$CAN/rnd-borrowclosure/tests/canary_borrow_closure.rs"
run C282 canary-unseeded-random-borrowed-closure fail 'tests/canary_borrow_closure.rs:4: ' "$CAN/rnd-borrowclosure" seeded_rng_gate "$CAN/rnd-borrowclosure"
# C283 (Codex P2 on #102): a constructor passed as a function value runs on the spawned thread
mk rnd-fnvalue; mkdir -p "$CAN/rnd-fnvalue/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let rng = std::thread::spawn(fastrand::Rng::new).join().unwrap();\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-fnvalue/tests/canary_fn_value.rs"
run C283 canary-unseeded-random-fn-value fail 'tests/canary_fn_value.rs:4: ' "$CAN/rnd-fnvalue" seeded_rng_gate "$CAN/rnd-fnvalue"
# C284 (Codex P2 on #102): chained type aliases of an RNG type
mk rnd-typechain; mkdir -p "$CAN/rnd-typechain/tests"; printf 'use fastrand::Rng;\ntype A = Rng;\ntype B = A;\n#[test]\nfn canary_check() {\n    let _ = B::new();\n}\n' > "$CAN/rnd-typechain/tests/canary_type_chain.rs"
run C284 canary-unseeded-random-type-alias-chain fail 'tests/canary_type_chain.rs:6: ' "$CAN/rnd-typechain" seeded_rng_gate "$CAN/rnd-typechain"
# C285 (Codex P2 on #102): an .await inside the draw's arguments
mk rnd-awaitarg; mkdir -p "$CAN/rnd-awaitarg/tests"; printf 'async fn pause() {}\nasync fn work() -> u64 {\n    fastrand::seed(7);\n    fastrand::u64({\n        pause().await;\n        0..100\n    })\n}\n#[test]\nfn canary_check() {\n    drop(work());\n}\n' > "$CAN/rnd-awaitarg/tests/canary_await_arg.rs"
run C285 canary-unseeded-random-await-in-args fail 'tests/canary_await_arg.rs:4: ' "$CAN/rnd-awaitarg" seeded_rng_gate "$CAN/rnd-awaitarg"
# C286 (Codex P2 on #102): OsRng built in a struct literal's field initializer
mk rnd-osrnglit; mkdir -p "$CAN/rnd-osrnglit/tests"; printf 'struct Holder {\n    rng: rand::rngs::OsRng,\n}\n#[test]\nfn canary_check() {\n    let mut h = Holder { rng: rand::rngs::OsRng };\n    let _ = rand::RngCore::next_u64(&mut h.rng);\n}\n' > "$CAN/rnd-osrnglit/tests/canary_osrng_literal.rs"
run C286 canary-unseeded-random-osrng-struct-literal fail 'tests/canary_osrng_literal.rs:6: ' "$CAN/rnd-osrnglit" seeded_rng_gate "$CAN/rnd-osrnglit"
# C287 (Codex P2 on #102): a type-directed fastrand default with no seed, and OsRng in a value tuple, still draw
mk rnd-dflttuple; mkdir -p "$CAN/rnd-dflttuple/tests"; printf '#[test]\nfn canary_check() {\n    let mut r: fastrand::Rng = Default::default();\n    let _ = r.u64(..);\n    let t = (1u8, rand::rngs::OsRng);\n    drop(t);\n}\n' > "$CAN/rnd-dflttuple/tests/canary_default_tuple.rs"
run C287 canary-unseeded-random-default-and-tuple fail 'tests/canary_default_tuple.rs:5: ' "$CAN/rnd-dflttuple" seeded_rng_gate "$CAN/rnd-dflttuple"
# C288 (Codex P2 on #102): a tuple struct built with OsRng is a value, beside its declaration
mk rnd-tuplestruct; mkdir -p "$CAN/rnd-tuplestruct/tests"; printf 'use rand::rngs::OsRng;\nstruct Holder(OsRng);\n#[test]\nfn canary_check() {\n    let mut h = Holder(OsRng);\n    let _ = rand::RngCore::next_u64(&mut h.0);\n}\n' > "$CAN/rnd-tuplestruct/tests/canary_tuple_struct.rs"
run C288 canary-unseeded-random-tuple-struct fail 'tests/canary_tuple_struct.rs:5: ' "$CAN/rnd-tuplestruct" seeded_rng_gate "$CAN/rnd-tuplestruct"
# C289 (Codex P2 on #102): a seed in a sibling block does not seed a later draw outside it
mk rnd-siblingseed; mkdir -p "$CAN/rnd-siblingseed/tests"; printf '#[test]\nfn canary_check() {\n    for _ in 0..1 {\n        fastrand::seed(7);\n    }\n    let _ = fastrand::u64(..);\n}\n' > "$CAN/rnd-siblingseed/tests/canary_sibling_seed.rs"
run C289 canary-unseeded-random-sibling-block-seed fail 'tests/canary_sibling_seed.rs:6: ' "$CAN/rnd-siblingseed" seeded_rng_gate "$CAN/rnd-siblingseed"
# C290 (Codex P2 on #102): ThreadRng built through a path-qualified Default trait
mk rnd-qualdefault; mkdir -p "$CAN/rnd-qualdefault/tests"; printf '#[test]\nfn canary_check() {\n    let mut r = <rand::rngs::ThreadRng as std::default::Default>::default();\n    let _ = rand::Rng::random::<u64>(&mut r);\n}\n' > "$CAN/rnd-qualdefault/tests/canary_qualified_default.rs"
run C290 canary-unseeded-random-qualified-default fail 'tests/canary_qualified_default.rs:3: ' "$CAN/rnd-qualdefault" seeded_rng_gate "$CAN/rnd-qualdefault"
# C291 (Codex P2 on #102): a seed under a cfg attribute may be compiled out and does not seed
mk rnd-cfgseed; mkdir -p "$CAN/rnd-cfgseed/tests"; printf '#[test]\nfn canary_check() {\n    #[cfg(feature = "never")]\n    fastrand::seed(7);\n    let _ = fastrand::u64(..);\n}\n' > "$CAN/rnd-cfgseed/tests/canary_cfg_seed.rs"
run C291 canary-unseeded-random-cfg-seed fail 'tests/canary_cfg_seed.rs:5: ' "$CAN/rnd-cfgseed" seeded_rng_gate "$CAN/rnd-cfgseed"
# C292 (Codex P2 on #102): a &mut closure runs wherever it is passed; the parent's seed does not reach it
mk rnd-mutclosure; mkdir -p "$CAN/rnd-mutclosure/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let f = &mut || fastrand::u64(..);\n    std::thread::scope(|s| {\n        s.spawn(f);\n    });\n}\n' > "$CAN/rnd-mutclosure/tests/canary_mut_closure.rs"
run C292 canary-unseeded-random-mut-closure fail 'tests/canary_mut_closure.rs:4: ' "$CAN/rnd-mutclosure" seeded_rng_gate "$CAN/rnd-mutclosure"
# C293 (Codex P2 on #102): an array repeat expression builds OsRng values
mk rnd-osrngarray; mkdir -p "$CAN/rnd-osrngarray/tests"; printf '#[test]\nfn canary_check() {\n    let a = [rand::rngs::OsRng; 1];\n    drop(a);\n}\n' > "$CAN/rnd-osrngarray/tests/canary_osrng_array.rs"
run C293 canary-unseeded-random-osrng-array-value fail 'tests/canary_osrng_array.rs:3: ' "$CAN/rnd-osrngarray" seeded_rng_gate "$CAN/rnd-osrngarray"
# C294 (Codex P2 on #102): a file loaded both by default name and by #[path] has a child directory per declaration
mk rnd-pathtwice; mkdir -p "$CAN/rnd-pathtwice/src/foo"; printf '\n#[cfg(test)]\nmod foo;\n#[cfg(test)]\n#[path = "foo.rs"]\nmod bar;\n' >> "$CAN/rnd-pathtwice/src/lib.rs"; printf 'mod child;\n#[test]\nfn canary_check() {\n    let _ = child::helper();\n}\n' > "$CAN/rnd-pathtwice/src/foo.rs"; printf 'pub fn helper() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-pathtwice/src/foo/child.rs"; printf 'pub fn helper() -> u64 {\n    0\n}\n' > "$CAN/rnd-pathtwice/src/child.rs"
run C294 canary-unseeded-random-path-twice fail 'src/foo/child.rs:2: ' "$CAN/rnd-pathtwice" seeded_rng_gate "$CAN/rnd-pathtwice"
# C295 (Codex P2 on #102): an imported ThreadRng built from a block-wrapped Default
mk rnd-wrapdflt2; mkdir -p "$CAN/rnd-wrapdflt2/tests"; printf 'use rand::{rngs::ThreadRng as Local, Rng};\n#[test]\nfn canary_check() {\n    let mut rng: Local = { Default::default() };\n    let _ = rng.random::<u64>();\n}\n' > "$CAN/rnd-wrapdflt2/tests/canary_wrap_default.rs"
run C295 canary-unseeded-random-wrapped-default fail 'tests/canary_wrap_default.rs:4: ' "$CAN/rnd-wrapdflt2" seeded_rng_gate "$CAN/rnd-wrapdflt2"
# C296 (Codex P2 on #102): a renamed OsRng built with braces
mk rnd-osrngbrace; mkdir -p "$CAN/rnd-osrngbrace/tests"; printf 'use rand::{rngs::OsRng as Entropy, RngCore};\n#[test]\nfn canary_check() {\n    let mut rng = Entropy {};\n    let _ = rng.next_u64();\n}\n' > "$CAN/rnd-osrngbrace/tests/canary_osrng_brace.rs"
run C296 canary-unseeded-random-osrng-brace fail 'tests/canary_osrng_brace.rs:4: ' "$CAN/rnd-osrngbrace" seeded_rng_gate "$CAN/rnd-osrngbrace"
# C297 (Codex P2 on #102): a feature-gated shadow may be compiled out; the glob-imported random stays bound
mk rnd-cfgshadow; printf '\n#[cfg(test)]\nmod cfgshadow {\n    use rand::*;\n    #[cfg(feature = "never")]\n    fn random<T: Default>() -> T {\n        T::default()\n    }\n    mod inner {\n        use super::random;\n        #[test]\n        fn canary_check() {\n            let _ = random::<u64>();\n        }\n    }\n}\n' >> "$CAN/rnd-cfgshadow/src/lib.rs"
run C297 canary-unseeded-random-cfg-shadow fail 'src/lib.rs:' "$CAN/rnd-cfgshadow" seeded_rng_gate "$CAN/rnd-cfgshadow"
# C298 (Codex P2 on #102): an OsRng annotation that directs a default construction builds one
mk rnd-osrngdflt; mkdir -p "$CAN/rnd-osrngdflt/tests"; printf '#[test]\nfn canary_check() {\n    let mut r: rand::rngs::OsRng = Default::default();\n    let _ = rand::RngCore::next_u64(&mut r);\n}\n' > "$CAN/rnd-osrngdflt/tests/canary_osrng_default.rs"
run C298 canary-unseeded-random-osrng-default fail 'tests/canary_osrng_default.rs:3: ' "$CAN/rnd-osrngdflt" seeded_rng_gate "$CAN/rnd-osrngdflt"
# C299 (Codex P2 on #102): a closure whose parameter has an array type keeps no seed exemption
mk rnd-arrclosure; mkdir -p "$CAN/rnd-arrclosure/tests"; printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let draw = |_: [u8; 0]| fastrand::u64(..);\n    std::thread::spawn(move || draw([])).join().unwrap();\n}\n' > "$CAN/rnd-arrclosure/tests/canary_arr_closure.rs"
run C299 canary-unseeded-random-array-closure fail 'tests/canary_arr_closure.rs:4: ' "$CAN/rnd-arrclosure" seeded_rng_gate "$CAN/rnd-arrclosure"
# C300 (Codex P2 on #102): a comparison inside a braced const generic does not hide a test helper
mk rnd-constcmp; printf '\nmod constcmp;\n' >> "$CAN/rnd-constcmp/src/lib.rs"; printf 'pub fn _a() -> u8 {\n    1\n}\n#[cfg(test)]\nfn helper() -> std::array::IntoIter<u64, { if 2 > 1 { 2 } else { 1 } }> {\n    [rand::random(), 0].into_iter()\n}\n' > "$CAN/rnd-constcmp/src/constcmp.rs"
run C300 canary-unseeded-random-const-compare fail 'src/constcmp.rs:6: ' "$CAN/rnd-constcmp" seeded_rng_gate "$CAN/rnd-constcmp"
# C307 (Codex P2 on #102): a glob-imported fastrand function that shares a primitive type's name is still a draw when
# passed as a value (`h(1, u64)`), while the casts and annotations around it name the type
mk rnd-primvalue; mkdir -p "$CAN/rnd-primvalue/tests"; printf 'use fastrand::*;\nfn h(_: u8, f: fn(std::ops::RangeFull) -> u64) -> u64 {\n    f(..)\n}\n#[test]\nfn canary_check() {\n    let n = h(1, u64) as u64;\n    let _: u64 = n;\n}\n' > "$CAN/rnd-primvalue/tests/canary_prim_value.rs"
run C307 canary-unseeded-random-primitive-name-value fail 'tests/canary_prim_value.rs:7: ' "$CAN/rnd-primvalue" seeded_rng_gate "$CAN/rnd-primvalue"
# M2: what S1j must NOT flag - comments (block and nested), string and raw-string literals, a seeded fastrand
# generator, and library code under cfg(not(test)): a scanner that matches text, not code, fails here
mk rnd-ok; printf '\n#[cfg(not(test))]\npub fn canary_lib_jitter() -> u8 {\n    rand::random()\n}\nmod canary_prod {\n    #[allow(unused_imports)]\n    use rand::rng as canary_gen;\n}\n#[cfg(test)]\nmod canary_scoped {\n    fn canary_gen() -> u64 {\n        42\n    }\n    #[test]\n    fn uses_own_fn() {\n        assert_eq!(canary_gen(), 42);\n    }\n}\n#[cfg(test)]\nmod canary_old {\n    // include!(\"../canary_old.inc\");\n    /* #[path = \"../canary_old.inc\"] mod old; */\n}\n#[cfg(test)]\nmod canary_ok {\n    /* rand::random() is not used here /* nested thread_rng() */ */\n    #[test]\n    fn seeded() {\n        let s = "rand::random()";\n        let r = r#"thread_rng() "q""#;\n        let mut g = fastrand::Rng::with_seed(7);\n        let mut sr = <rand::rngs::StdRng as rand::SeedableRng>::seed_from_u64(7);\n        let _ = (s, r, g.u8(..), sr.random::<u64>());\n    }\n}\n\n#[cfg(test)]\n#[path = \"canary_chosen.rs\"]\nmod canary_over;\ninclude!(\"../canary_nested.inc\");\nfn canary_pick() -> u64 {\n    42\n}\n#[test]\nfn canary_local_pick() {\n    assert_eq!(canary_pick(), 42);\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '\n#[allow(dead_code)]\nfn canary_prod_inc() {\n    include!(\"../canary_fninc.inc\");\n}\nfn canary_fidraw() -> u64 {\n    42\n}\n#[test]\nfn canary_fn_include() {\n    assert_eq!(canary_fidraw(), 42);\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '#[allow(unused_imports)]\nuse rand::random as canary_fidraw;\n' > "$CAN/rnd-ok/canary_fninc.inc"; printf '\n#[test]\nfn canary_cstr() {\n    let text = cr#\"\" rand::random() \"\"#;\n    assert!(!text.is_empty());\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '\n#[cfg(test)]\nmod canary_errty {\n    use getrandom::Error;\n    #[allow(dead_code)]\n    fn ignore(_: Error) {}\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_shadow;\n#[cfg(test)]\nfn canary_err() -> Result<u64, getrandom::Error> {\n    Ok(42)\n}\n#[test]\nfn canary_shadowed() {\n    let canary_shadow = || 42u64;\n    assert_eq!(canary_shadow(), canary_err().unwrap());\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_fsdraw;\n#[cfg(test)]\nmod canary_unit3 {\n    #[allow(dead_code)]\n    fn helper() {\n        #[allow(unused_imports)]\n        use super::canary_fsdraw as canary_fsample;\n    }\n    fn canary_fsample() -> u64 {\n        42\n    }\n    #[test]\n    fn canary_check() {\n        assert_eq!(canary_fsample(), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_ndraw;\n#[cfg(test)]\nmod canary_unit2 {\n    fn canary_ndraw() -> u64 {\n        42\n    }\n    mod nested {\n        #[test]\n        fn canary_check() {\n            let mut rng = <rand::rngs::StdRng as rand::SeedableRng>::seed_from_u64(7);\n            let _ = rand::Rng::random::<u64>(&mut rng);\n            assert_eq!(super::canary_ndraw(), 42);\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_cdraw;\n#[cfg(test)]\nmod canary_child {\n    fn canary_cdraw() -> u64 {\n        42\n    }\n    #[test]\n    fn canary_own() {\n        let mut r: fastrand::Rng = fastrand::Rng::with_seed(7);\n        assert_eq!(canary_cdraw() + u64::from(r.u8(..)) / 256, 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '\npub fn canary_prod3() -> u64 {\n    use rand::random as canary_fdraw;\n    canary_fdraw()\n}\nfn canary_fdraw() -> u64 {\n    42\n}\n#[test]\nfn canary_fn_local() {\n    assert_eq!(canary_fdraw(), 42);\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf 'mod canary_prod2 {\n    #[allow(unused_imports)]\n    use rand::random as canary_pick;\n}\n' > "$CAN/rnd-ok/canary_nested.inc"; printf '\n#[allow(unused_imports)]\nuse rand::random as canary_root_draw;\n#[cfg(test)]\nmod canary_sib;\n' >> "$CAN/rnd-ok/src/lib.rs"; printf '#[allow(dead_code)]\nfn canary_first() {\n    #[allow(unused_imports)]\n    use super::canary_root_draw as canary_osample;\n}\nfn canary_osample() -> u64 {\n    42\n}\n#[test]\nfn canary_ocheck() {\n    assert_eq!(canary_osample(), 42);\n}\nmod a {\n    #[allow(unused_imports)]\n    use super::super::canary_root_draw as canary_sample;\n}\nmod b {\n    fn canary_sample() -> u64 {\n        42\n    }\n    #[test]\n    fn canary_check() {\n        assert_eq!(canary_sample(), 42);\n    }\n}\nuse super::canary_root_draw;\n' > "$CAN/rnd-ok/src/canary_sib.rs"; printf '#[test]\nfn canary_unused() {\n    let _: u64 = rand::random();\n}\n' > "$CAN/rnd-ok/canary_old.inc"; printf 'pub fn draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-ok/src/canary_over.rs"; printf '#[test]\nfn canary_chosen() {\n    assert_eq!(1 + 1, 2);\n}\n' > "$CAN/rnd-ok/src/canary_chosen.rs"
printf '\n#[allow(unused_imports)]\nuse rand::random as canary_idraw;\n#[cfg(test)]\nmod canary_incchild {\n    include!(\"../canary_ichecks.inc\");\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf 'fn canary_idraw() -> u64 {\n    42\n}\n#[test]\nfn canary_icheck() {\n    assert_eq!(canary_idraw(), 42);\n}\n' > "$CAN/rnd-ok/canary_ichecks.inc"
printf '\n#[cfg(test)]\nmod canary_param {\n    #[allow(unused_imports)]\n    use rand::random as canary_pdraw;\n    fn apply(canary_pdraw: fn() -> u64) -> u64 {\n        canary_pdraw()\n    }\n    #[test]\n    fn canary_callback() {\n        assert_eq!(apply(|| 42), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_method {\n    #[allow(unused_imports)]\n    use rand::random as canary_mdraw;\n    struct Fixed;\n    impl Fixed {\n        fn canary_mdraw(&self) -> u64 {\n            42\n        }\n    }\n    #[test]\n    fn canary_method_call() {\n        assert_eq!(Fixed.canary_mdraw(), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_closure {\n    #[allow(unused_imports)]\n    use rand::random as canary_cldraw;\n    #[test]\n    fn canary_closure_param() {\n        let apply = |canary_cldraw: fn() -> u64| canary_cldraw();\n        let block = |canary_cldraw: fn() -> u64| {\n            canary_cldraw()\n        };\n        assert_eq!(apply(|| 42) + block(|| 0), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_arrret {\n    #[allow(unused_imports)]\n    use rand::random as canary_adraw;\n    fn apply(canary_adraw: fn() -> u64) -> [u64; 1] {\n        [canary_adraw()]\n    }\n    #[test]\n    fn canary_array_return() {\n        assert_eq!(apply(|| 42), [42]);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(not(test))]\npub fn canary_prod_jitter() -> u64 {\n    rand::random()\n}\npub fn canary_inner_only() -> u64 {\n    #![cfg(test)]\n    42\n}\n#[cfg(test)]\nmod canary_loops {\n    #[allow(unused_imports)]\n    use rand::random as canary_ldraw;\n    #[test]\n    fn canary_loop_bindings() {\n        for canary_ldraw in [|| 42u64] {\n            assert_eq!(canary_ldraw(), 42);\n        }\n        if let Some(canary_ldraw) = Some(|| 1u64) {\n            assert_eq!(canary_ldraw(), 1);\n        }\n        let mut it = [|| 2u64].into_iter();\n        while let Some(canary_ldraw) = it.next() {\n            assert_eq!(canary_ldraw(), 2);\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_arms {\n    #[allow(unused_imports)]\n    use rand::random as canary_mdraw2;\n    #[test]\n    fn canary_match_arm() {\n        let callback: Option<fn() -> u64> = Some(|| 42);\n        match callback {\n            Some(canary_mdraw2) => assert_eq!(canary_mdraw2(), 42),\n            None => (),\n        }\n        match callback {\n            Some(canary_mdraw2) if true => {\n                assert_eq!(canary_mdraw2(), 42);\n            }\n            _ => (),\n        }\n        let mut g = fastrand:: /* seeded */ Rng::with_seed(7);\n        let _ = g.u8(..);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_guards {\n    #[allow(unused_imports)]\n    use rand::random as canary_gdraw;\n    #[test]\n    fn canary_match_guard() {\n        let callback: Option<fn() -> u64> = Some(|| 42);\n        match callback {\n            Some(canary_gdraw) if canary_gdraw() == 42 => (),\n            _ => (),\n        }\n        match 1 {\n            0 => (),\n            _ => match callback {\n                Some(canary_gdraw) if canary_gdraw() > 0 => (),\n                _ => (),\n            },\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_destructure {\n    #[allow(unused_imports)]\n    use rand::random as canary_ddraw;\n    #[test]\n    fn canary_tuple_let() {\n        let (canary_ddraw,) = (|| 42u64,);\n        assert_eq!(canary_ddraw(), 42);\n    }\n    #[test]\n    fn canary_fastrand_glob_seeded() {\n        use fastrand::*;\n        let mut g = Rng::with_seed(7);\n        let _ = g.u8(..);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_letchain {\n    #[allow(unused_imports)]\n    use rand::random as canary_cdraw;\n    #[test]\n    fn canary_let_chain() {\n        if let Some(canary_cdraw) = Some(|| 42u64) && canary_cdraw() == 42 {\n            assert_eq!(canary_cdraw(), 42);\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_bare_param {\n    #[allow(unused_imports)]\n    use rand::thread_rng;\n    fn apply(thread_rng: fn() -> u64) -> u64 {\n        thread_rng()\n    }\n    #[test]\n    fn canary_bare_builtin_param() {\n        assert_eq!(apply(|| 42), 42);\n        if true && let Some(f) = Some(|| 1u64) {\n            assert_eq!(f(), 1);\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(not(any(test, feature = "canary_production")))]\npub fn canary_prod_only() -> u64 {\n    rand::random()\n}\n#[cfg(test)]\nmod canary_methods {\n    struct Fixed;\n    impl Fixed {\n        fn thread_rng(&self) -> u64 {\n            42\n        }\n    }\n    #[test]\n    fn canary_method_call() {\n        assert_eq!(Fixed.thread_rng(), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(feature = "canary_never")]\n#[cfg_attr(test, path = "canary_never.rs")]\nmod canary_prod_mod;\n' >> "$CAN/rnd-ok/src/lib.rs"; printf 'pub fn canary_prod_draw() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-ok/src/canary_prod_mod.rs"
printf '\n#[cfg(test)]\nmod canary_struct_pat {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    struct Config {\n        draw: fn() -> u64,\n    }\n    #[test]\n    fn canary_struct_pattern() {\n        if let Some(Config { draw }) = Some(Config { draw: || 42 }) {\n            assert_eq!(draw(), 42);\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_loop_pat {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    struct Config {\n        draw: fn() -> u64,\n    }\n    #[test]\n    fn canary_loop_struct_pattern() {\n        for Config { draw } in [Config { draw: || 42 }] {\n            assert_eq!(draw(), 42);\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_local_fn {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    #[test]\n    fn canary_local_function_item() {\n        fn draw() -> u64 {\n            42\n        }\n        assert_eq!(draw(), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_local_const {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    #[test]\n    #[allow(non_upper_case_globals)]\n    fn canary_local_const_item() {\n        const draw: fn() -> u64 = || 42;\n        assert_eq!(draw(), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_local_use {\n    mod fixed {\n        pub fn draw() -> u64 {\n            42\n        }\n    }\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    #[test]\n    fn canary_block_local_import() {\n        use self::fixed::draw;\n        assert_eq!(draw(), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_arm_struct {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    struct Config {\n        draw: fn() -> u64,\n    }\n    #[test]\n    fn canary_arm_shorthand() {\n        match Some(Config { draw: || 42 }) {\n            Some(Config { draw }) => assert_eq!(draw(), 42),\n            None => (),\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_arm_direct {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    struct Config {\n        draw: fn() -> u64,\n    }\n    #[test]\n    fn canary_arm_direct_struct() {\n        match (Config { draw: || 42 }) {\n            Config { draw } => assert_eq!(draw(), 42),\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_arm_closure {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    #[test]\n    fn canary_arm_closure_param() {\n        let apply: fn(fn() -> u64) -> u64 = match true {\n            true => |draw: fn() -> u64| draw(),\n            false => |draw: fn() -> u64| draw(),\n        };\n        assert_eq!(apply(|| 42), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_async_closure {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    #[test]\n    fn canary_async_param() {\n        let apply = async |draw: fn() -> u64| draw();\n        let _ = apply(|| 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_turbofish_closure {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    fn pair<A, B>(_: A, b: B) -> B {\n        b\n    }\n    #[test]\n    fn canary_generic_comma() {\n        let apply = |draw: fn() -> u64| pair::<u8, u64>(0, draw());\n        let _ = apply(|| 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_borrowed_closure {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    #[test]\n    fn canary_borrowed_param() {\n        let apply = &|draw: fn() -> u64| draw();\n        assert_eq!(apply(|| 42), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_arm_turbofish {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    fn pair<A, B>(_: A, b: B) -> B {\n        b\n    }\n    #[test]\n    fn canary_arm_generic_comma() {\n        let callback: Option<fn() -> u64> = Some(|| 42);\n        let _ = match callback {\n            Some(draw) => pair::<u8, u64>(0, draw()),\n            None => 0,\n        };\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
printf '\n#[cfg(test)]\nmod canary_group_mixed {\n    #[allow(unused_imports)]\n    use {rand::{self as entropy, SeedableRng}, std::mem::size_of};\n    #[test]\n    fn canary_seeded_through_group_alias() {\n        let _ = entropy::rngs::StdRng::seed_from_u64(7);\n    }\n}\n#[cfg(test)]\nmod canary_local_mod {\n    #[allow(unused_imports)]\n    use rand as entropy;\n    #[test]\n    fn canary_mod_shadows_alias() {\n        mod entropy {\n            pub fn random() -> u64 {\n                42\n            }\n        }\n        assert_eq!(entropy::random(), 42);\n    }\n}\n#[cfg(test)]\nmod canary_include_shadow {\n    #[allow(unused_imports)]\n    use rand::random as draw;\n    #[test]\n    fn canary_local_reaches_include() {\n        let draw = || 42u64;\n        assert_eq!(include!("canary_expression.inc"), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"; printf 'draw()\n' > "$CAN/rnd-ok/src/canary_expression.inc"
# Codex P2 on #102: a local `mod rand` inside the test shadows the crate behind `rand::random()`
printf '\n#[test]\nfn canary_local_rand_mod() {\n    mod rand {\n        pub fn random() -> u64 {\n            42\n        }\n    }\n    assert_eq!(rand::random(), 42);\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
# Codex P2 on #102: a scoped `use crate::fixed as entropy;` shadows an outer `use rand as entropy;`
printf '\npub mod canary_fixed {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[cfg(test)]\nmod canary_use_shadow {\n    #[allow(unused_imports)]\n    use rand as entropy;\n    #[test]\n    fn canary_check() {\n        use crate::canary_fixed as entropy;\n        assert_eq!(entropy::random(), 42);\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
# Codex P2 on #102: a scoped `use crate::fixed as entropy;` shadows from the start of its block, before its own line
printf '\n#[cfg(test)]\nmod canary_use_after {\n    #[allow(unused_imports)]\n    use rand as entropy;\n    #[test]\n    fn canary_check() {\n        assert_eq!(entropy::random(), 42);\n        use crate::canary_fixed as entropy;\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
# Codex P2 on #102: a local `mod rand` at an include! site shadows `rand::random()` in the included expression
printf 'rand::random()\n' > "$CAN/rnd-ok/src/canary_mod_expression.inc"
printf '\n#[test]\nfn canary_include_mod_shadow() {\n    mod rand {\n        pub fn random() -> u64 {\n            42\n        }\n    }\n    let v: u64 = include!("canary_mod_expression.inc");\n    assert_eq!(v, 42);\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
# Codex P2 on #102: a file-level explicit `use crate::canary_fixed::random;` beats a file-level `use rand::*;`
mkdir -p "$CAN/rnd-ok/tests"; printf '#[allow(unused_imports)]\nuse rand::*;\nuse crate::canary_fixed::random;\nmod canary_fixed {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(random(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_glob_explicit.rs"
# Codex P2 on #102: an out-of-line `mod rand;` (tests/rand.rs) shadows the rand crate
printf 'mod rand;\n#[test]\nfn canary_check() {\n    assert_eq!(rand::random(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_outline_mod.rs"; printf 'pub fn random() -> u64 {\n    42\n}\n' > "$CAN/rnd-ok/tests/rand.rs"
# Codex P2 on #102: a crate alias in one function does not rename `entropy` in another scope
printf 'mod fixed {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[allow(dead_code)]\nfn other() {\n    #[allow(unused_imports)]\n    use rand as entropy;\n}\nuse crate::fixed as entropy;\nuse entropy::random as draw;\n#[test]\nfn canary_check() {\n    assert_eq!(draw(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_scoped_alias.rs"
# Codex P2 on #102: a nearer `use crate::fixed as entropy;` hides a root `use rand as entropy;`
printf '#[allow(unused_imports)]\nuse rand as entropy;\nmod fixed {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    use crate::fixed as entropy;\n    use entropy::random as draw;\n    assert_eq!(draw(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_alias_shadowed.rs"
# Codex P2 on #102: a local `mod entropy` hides an outer `use rand as entropy;` for re-imports
printf '#[allow(unused_imports)]\nuse rand as entropy;\n#[test]\nfn canary_check() {\n    mod entropy {\n        pub fn random() -> u64 {\n            42\n        }\n    }\n    use entropy::random as draw;\n    assert_eq!(draw(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_alias_mod.rs"
# Codex P2 on #102: a crate's own generic `fn random<T: Default>()` is no RNG call
printf 'fn random<T: Default>() -> T {\n    T::default()\n}\n#[test]\nfn canary_check() {\n    assert_eq!(random::<u64>(), 0);\n}\n' > "$CAN/rnd-ok/tests/canary_own_generic.rs"
# Codex P2 on #102: `fixed::rand::random()` names a local module's function, not the rand crate
printf 'mod fixed {\n    pub mod rand {\n        pub fn random() -> u64 {\n            42\n        }\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(fixed::rand::random(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_qualified_mod.rs"
# Codex P2 on #102: `use rand::random as draw;` from a local `mod rand` imports the module's function
printf 'mod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\nuse rand::random as draw;\n#[test]\nfn canary_check() {\n    assert_eq!(draw(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_local_mod_import.rs"
# a seeded fastrand Rng through the imported type stays allowed
printf 'use fastrand::Rng;\n#[test]\nfn canary_check() {\n    let mut rng: Rng = Rng::with_seed(7);\n    let _ = rng.u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_imp_seeded.rs"
# Codex P2 on #102: a `#[cfg(all(test))] mod rand` is certainly compiled in, so its function is the module's
printf '#[cfg(all(test))]\nmod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\nuse rand::random as draw;\n#[test]\nfn canary_check() {\n    assert_eq!(draw(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_all_mod.rs"
# Codex P2 on #102: `crate::rand::random()` names the crate root's own `mod rand`
printf 'mod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(crate::rand::random(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_crate_mod_path.rs"
# Codex P2 on #102: a lint-only cfg_attr cannot remove the shadowing `mod rand`
printf '#[cfg_attr(test, allow(dead_code))]\nmod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(rand::random(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_attr_mod.rs"
# Codex P2 on #102: a compiled-out crate alias is not forwarded into an included file
printf 'use entropy::random as draw;\n' > "$CAN/rnd-ok/tests/cfg_alias_imports.inc"
printf 'mod entropy {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[cfg(not(test))]\nuse rand as entropy;\ninclude!("cfg_alias_imports.inc");\n#[test]\nfn canary_check() {\n    assert_eq!(draw(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_include_cfg_alias.rs"
# Codex P2 on #102: a type's own associated `thread_rng()` is not rand's
printf 'struct Fixed;\nimpl Fixed {\n    fn thread_rng() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(Fixed::thread_rng(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_assoc_thread_rng.rs"
# Codex P2 on #102: a production-only #[cfg(not(test))] helper in a test file is compiled out of the test build
printf '#[cfg(not(test))]\npub fn production_only() -> u64 {\n    rand::random()\n}\n#[test]\nfn canary_check() {\n    assert_eq!(1 + 1, 2);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_not_test_item.rs"
# Codex P2 on #102: fastrand's thread-local generator seeded first is reproducible
printf 'use fastrand::{seed, u8};\n#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let _ = fastrand::u32(..);\n    let _ = fastrand::Rng::new();\n}\n#[test]\nfn canary_check_imported() {\n    seed(7);\n    let _ = u8(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fastrand_seeded.rs"
# Codex P2 on #102: an out-of-line module declared #[cfg(not(test))] is not loaded in the test build
printf 'pub fn production_only() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-ok/prod_only.inc"
printf '#[cfg(not(test))]\n#[path = "../prod_only.inc"]\nmod prod;\n#[test]\nfn canary_check() {\n    assert_eq!(1 + 1, 2);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_not_test_mod.rs"
# Codex P2 on #102: a nested test module's `use super::*` reaches the test module's own fn draw, not lib.rs's import
printf '\n#[allow(unused_imports)]\nuse rand::random as canary_nsdraw;\n#[cfg(test)]\nmod canary_nstests {\n    use super::*;\n    fn canary_nsdraw() -> u64 {\n        4\n    }\n    mod nested {\n        use super::*;\n        #[test]\n        fn canary_check() {\n            assert_eq!(canary_nsdraw(), 4);\n        }\n    }\n}\n' >> "$CAN/rnd-ok/src/lib.rs"
# Codex P2 on #102: a compiled-out RNG import does not resolve a type alias of a local type
printf '#[cfg(not(test))]\n#[allow(unused_imports)]\nuse fastrand::Rng;\n#[cfg(test)]\nstruct Rng;\n#[cfg(test)]\nimpl Rng {\n    fn new() -> Self {\n        Rng\n    }\n}\ntype Generator = Rng;\n#[test]\nfn canary_check() {\n    let _g = Generator::new();\n}\n' > "$CAN/rnd-ok/tests/canary_type_alias_cfg_import.rs"
# Codex P2 on #102: a renamed fastrand draw after fastrand's seed; a helper that only a compiled-out mod loads
printf 'use fastrand::{seed, u64 as draw};\n#[test]\nfn canary_check() {\n    seed(7);\n    let _ = draw(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_renamed.rs"
printf '#[cfg(not(test))]\n#[path = "canary_prodsup/prod.rs"]\nmod prod;\n#[test]\nfn canary_check() {\n    assert_eq!(1 + 1, 2);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_path_helper.rs"; mkdir -p "$CAN/rnd-ok/tests/canary_prodsup"; printf 'pub fn jitter() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-ok/tests/canary_prodsup/prod.rs"
# Codex P2 on #102: a compiled-out RNG import beside a test-only deterministic one; a compiled-out module's own child
printf 'mod fixed {\n    pub fn random() -> u64 {\n        4\n    }\n}\n#[cfg(not(test))]\n#[allow(unused_imports)]\nuse rand::random;\n#[cfg(test)]\nuse fixed::random;\n#[test]\nfn canary_check() {\n    assert_eq!(random(), 4);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_import_swap.rs"
printf '#[cfg(not(test))]\nmod canary_prodmod;\n#[test]\nfn canary_check() {\n    assert_eq!(1 + 1, 2);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_mod_tree.rs"; mkdir -p "$CAN/rnd-ok/tests/canary_prodmod"; printf 'mod helper;\n' > "$CAN/rnd-ok/tests/canary_prodmod/mod.rs"; printf 'pub fn jitter() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-ok/tests/canary_prodmod/helper.rs"
# Codex P2 on #102: direct fastrand imports of seed and of a draw
printf 'use fastrand::seed;\n#[test]\nfn canary_check() {\n    seed(7);\n    let _ = fastrand::u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_direct_seed.rs"; printf 'use fastrand::u64;\n#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let _ = u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_direct_draw.rs"
# Codex P2 on #102: fastrand's seed imported under another name
printf 'use fastrand::{seed as init, u64};\n#[test]\nfn canary_check() {\n    init(7);\n    let _ = u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_seed_renamed.rs"
# Codex P2 on #102: fastrand seeded and drawn through a crate alias
printf 'use fastrand as f;\n#[test]\nfn canary_check() {\n    f::seed(7);\n    let _ = f::u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_crate_alias.rs"
# Codex P2 on #102: an inner #![cfg(not(test))] compiles the whole file out
printf '#![cfg(not(test))]\nfn production_helper() -> u64 {\n    rand::random()\n}\n' > "$CAN/rnd-ok/tests/canary_inner_cfg_off.rs"
# Codex P2 on #102: a test's own struct Rng shadows an imported fastrand::Rng
printf '#[allow(unused_imports)]\nuse fastrand::Rng;\n#[test]\nfn canary_check() {\n    struct Rng;\n    impl Rng {\n        fn new() -> Self {\n            Self\n        }\n    }\n    let _ = Rng::new();\n}\n' > "$CAN/rnd-ok/tests/canary_local_rng_type.rs"
# Codex P2 on #102: self::rand:: names a local mod rand
printf 'mod rand {\n    pub fn random() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(self::rand::random(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_self_rand.rs"
# Codex P2 on #102: OsRng named only as a type
printf '#[test]\nfn canary_check() {\n    assert_eq!(std::mem::size_of::<rand::rngs::OsRng>(), 0);\n}\nfn _takes(_r: rand::rngs::OsRng) {}\n' > "$CAN/rnd-ok/tests/canary_osrng_type.rs"
# Codex P2 on #102: a compiled-out nested include! shares no imports
printf 'include!("canary_cfg_include_outer.inc");\n#[test]\nfn canary_check() {\n    assert_eq!(draw(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_cfg_include.rs"; printf 'mod fixed {\n    pub fn draw() -> u64 {\n        42\n    }\n}\n#[cfg(not(test))]\ninclude!("canary_cfg_include_rng.inc");\nuse fixed::draw;\n' > "$CAN/rnd-ok/tests/canary_cfg_include_outer.inc"; printf 'use rand::random as draw;\n' > "$CAN/rnd-ok/tests/canary_cfg_include_rng.inc"
# Codex P2 on #102: a renamed OsRng named only as a type
printf 'use rand::rngs::OsRng as Entropy;\nfn _take(_: Entropy) {}\n#[test]\nfn canary_check() {}\n' > "$CAN/rnd-ok/tests/canary_osrng_renamed_type.rs"
# Codex P2 on #102: a local module's own thread_rng; an imported fastrand::Rng built after fastrand::seed
printf 'mod mock {\n    pub fn thread_rng() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(mock::thread_rng(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_mod_thread_rng.rs"
printf 'use fastrand::Rng as Generator;\n#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let _ = Generator::new().u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_ctor_import.rs"
# Codex P2 on #102: a seeded type-directed fastrand default; OsRng only as a type in an alias or a tuple type
printf 'use fastrand::Rng;\n#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let mut a: fastrand::Rng = Default::default();\n    let mut b: Rng = Default::default();\n    let _ = (a.u64(..), b.u64(..));\n}\n' > "$CAN/rnd-ok/tests/canary_fast_default_typed.rs"
printf 'use rand::rngs::OsRng;\ntype Entropy = rand::rngs::OsRng;\nfn _f(_: Entropy) {}\n#[test]\nfn canary_check() {\n    let _ = std::mem::size_of::<(OsRng,)>();\n    let _ = std::mem::size_of::<(u8, rand::rngs::OsRng)>();\n}\n' > "$CAN/rnd-ok/tests/canary_osrng_alias_tuple.rs"
# Codex P2 on #102: seed and draw in the same loop body; OsRng as a tuple-struct, variant, tuple-type and return type
printf '#[test]\nfn canary_check() {\n    for _ in 0..2 {\n        fastrand::seed(7);\n        let _ = fastrand::u64(..);\n    }\n}\n' > "$CAN/rnd-ok/tests/canary_fast_seed_loop.rs"
printf 'use rand::rngs::OsRng;\nstruct Holder(OsRng);\nenum Source {\n    Os(OsRng),\n}\nfn _take(_: (OsRng,)) {}\nfn _make() -> OsRng {\n    unimplemented!()\n}\n#[test]\nfn canary_check() {\n    let _ = (std::mem::size_of::<Holder>(), std::mem::size_of::<Source>());\n}\n' > "$CAN/rnd-ok/tests/canary_osrng_tuple_types.rs"
# Codex P2 on #102: a lint attribute on a seed statement; a compiled-out fn with a braced const argument in its signature
printf '#[test]\nfn canary_check() {\n    #[allow(unused)]\n    fastrand::seed(7);\n    let _ = fastrand::u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_seed_attr.rs"
printf '#[cfg(not(test))]\nfn _production_only() -> std::array::IntoIter<u64, { 1 + 1 }> {\n    [rand::random(), 0].into_iter()\n}\n#[test]\nfn canary_check() {}\n' > "$CAN/rnd-ok/tests/canary_cfg_off_const_generic.rs"
# Codex P2 on #102: a seeded fastrand Rng through a type alias; OsRng as an array element type and a first generic argument
printf 'use fastrand::Rng;\ntype Generator = Rng;\n#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let _ = Generator::new();\n}\n' > "$CAN/rnd-ok/tests/canary_fast_alias_ctor.rs"
printf '#[test]\nfn canary_check() {\n    let _ = std::mem::size_of::<[rand::rngs::OsRng; 1]>();\n    let _ = std::mem::size_of::<Result<rand::rngs::OsRng, ()>>();\n}\n' > "$CAN/rnd-ok/tests/canary_osrng_array_generic.rs"
# Codex P2 on #102: a seed and a draw in the same spawned closure; an impl for a renamed OsRng is no construction
printf '#[test]\nfn canary_check() {\n    let _ = std::thread::spawn(|| {\n        fastrand::seed(7);\n        fastrand::u64(..)\n    })\n    .join()\n    .unwrap();\n}\n' > "$CAN/rnd-ok/tests/canary_fast_seed_closure.rs"
printf 'use rand::rngs::OsRng as Entropy;\ntrait Marker {}\nimpl Marker for Entropy {}\n#[test]\nfn canary_check() {}\n' > "$CAN/rnd-ok/tests/canary_osrng_impl_empty.rs"
# Codex P2 on #102: a seeded fastrand Rng built from a wrapped Default
printf '#[test]\nfn canary_check() {\n    fastrand::seed(7);\n    let r: fastrand::Rng = { Default::default() };\n    let _ = r.u64(..);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_wrapped_default.rs"
# Codex P2 on #102: a local type's own from_entropy is no RNG constructor
printf 'struct Fixed;\nimpl Fixed {\n    fn from_entropy() -> u64 {\n        42\n    }\n}\n#[test]\nfn canary_check() {\n    assert_eq!(Fixed::from_entropy(), 42);\n}\n' > "$CAN/rnd-ok/tests/canary_local_from_entropy.rs"
printf 'use fastrand::*;\nuse std::collections::HashMap;\nfn widen(x: u32) -> u64 {\n    x as u64\n}\n#[test]\nfn canary_check() {\n    let mut g = Rng::with_seed(7);\n    let n = g.u32(..);\n    let m: u64 = n as u64;\n    let mut seen: HashMap<String, u64> = HashMap::new();\n    seen.insert(String::new(), m);\n    let arr: [u64; 2] = [widen(n), m];\n    let r: &u64 = &arr[0];\n    let v: Vec<u64> = vec![*r];\n    assert_eq!(v.len() + seen.len(), 2);\n}\n' > "$CAN/rnd-ok/tests/canary_fast_glob_prim_types.rs"
run M2 seeded-rng-gate-no-false-positives pass - "$CAN/rnd-ok" seeded_rng_gate "$CAN/rnd-ok"
# C37: cfg(test) fork - the tests see one body, the shipped crate the other
fork_canary fork-test '    #[cfg(test)]
    return 1;
    #[cfg(not(test))]
    2'
run C37 canary-cfg-test-fork fail '^JUDGE-FORK src/lib.rs:[0-9]+: #\[cfg\(test\)\]' "$CAN/fork-test" judge_forks "$CAN/fork-test"
# C38/C39: debug_assertions fork - S1g flags it; S1f catches it too (release turns debug_assertions off)
fork_canary fork-debug '    if cfg!(debug_assertions) { 1 } else { 2 }' with-test
run C38 canary-debug-assertions-fork fail '^JUDGE-FORK src/lib.rs:[0-9]+: if cfg!\(debug_assertions\)' "$CAN/fork-debug" judge_forks "$CAN/fork-debug"
CARGO_TARGET_DIR="$CAN/fork-debug/target" run C39 canary-debug-assertions-fork-release fail 'RELEASE-TESTS FAILED' "$CAN/fork-debug" release_tests "$CAN/fork-debug"
# C40/C41: a fork only Kani / only clippy would see
fork_canary fork-kani '    #[cfg(kani)]
    return 1;
    #[cfg(not(kani))]
    2'
run C40 canary-cfg-kani-fork fail '^JUDGE-FORK src/lib.rs:[0-9]+: #\[cfg\(kani\)\]' "$CAN/fork-kani" judge_forks "$CAN/fork-kani"
fork_canary fork-clippy '    #[cfg(not(clippy))]
    return 2;
    #[cfg(clippy)]
    1'
run C41 canary-cfg-clippy-fork fail '^JUDGE-FORK src/lib.rs:[0-9]+: #\[cfg\(not\(clippy\)\)\]' "$CAN/fork-clippy" judge_forks "$CAN/fork-clippy"
# C42: the same fork with the cfg expression spread over several lines (the scan reads whole expressions)
fork_canary fork-multiline '    #[cfg(any(
        test,
        kani
    ))]
    return 1;
    #[cfg(not(any(test, kani)))]
    2'
run C42 canary-multiline-cfg-fork fail '^JUDGE-FORK src/lib.rs:[0-9]+: #\[cfg\(any\($' "$CAN/fork-multiline" judge_forks "$CAN/fork-multiline"
# C43: a char literal '"' before the fork must not hide it (no string/comment skipping in the scan)
fork_canary fork-charlit "    const _Q: char = '\"';
    #[cfg(test)]
    return 1;
    #[cfg(not(test))]
    2"
run C43 canary-fork-after-char-literal fail '^JUDGE-FORK src/lib.rs:[0-9]+: #\[cfg\(test\)\]' "$CAN/fork-charlit" judge_forks "$CAN/fork-charlit"
# C44: a comment holding ')' inside the cfg expression must not cut it short before the judging identifier
fork_canary fork-comment-paren '    #[cfg(any(/* )) */ test))]
    return 1;
    #[cfg(not(/* )) */ test))]
    2'
run C44 canary-fork-comment-paren fail '^JUDGE-FORK src/lib.rs:[0-9]+: #\[cfg\(any\(/\* \)\) \*/ test\)\)\]' "$CAN/fork-comment-paren" judge_forks "$CAN/fork-comment-paren"
# C45: a backslash char literal before the fork and another char literal after it (escape consumed as a unit)
fork_canary fork-backslash "    const _B: char = '\\\\';
    #[cfg(test)]
    return 1;
    #[cfg(not(test))]
    let _q: char = 'q';
    #[cfg(not(test))]
    2"
run C45 canary-fork-after-backslash-char fail '^JUDGE-FORK src/lib.rs:[0-9]+: #\[cfg\(test\)\]' "$CAN/fork-backslash" judge_forks "$CAN/fork-backslash"
# C46: the fork lives in a #[path = "../..."] module outside src/ - the scan follows what the build compiles
mk fork-path; [ -f "$ROOT/spec-paths.txt" ] && cp "$ROOT/spec-paths.txt" "$CAN/fork-path/"
printf '#[must_use]\npub fn value() -> u32 {\n    #[cfg(test)]\n    return 1;\n    #[cfg(not(test))]\n    2\n}\n' > "$CAN/fork-path/impl_outside_src.rs"
printf '\n#[path = "../impl_outside_src.rs"]\nmod imp;\n#[must_use]\npub fn canary_fork() -> u32 {\n    imp::value()\n}\n' >> "$CAN/fork-path/src/lib.rs"
CARGO_TARGET_DIR="$CAN/fork-path/target" run C46 canary-fork-in-path-module fail '^JUDGE-FORK impl_outside_src.rs:[0-9]+: #\[cfg\(test\)\]' "$CAN/fork-path" judge_forks "$CAN/fork-path"
# C47: cfg! invoked with brackets and braces - every delimiter of the built-in macro is scanned
fork_canary fork-delims '    if cfg![test] { return 1; }
    if cfg!{test} { 1 } else { 2 }'
run C47 canary-cfg-bang-other-delimiters fail '^JUDGE-FORK src/lib.rs:[0-9]+: if cfg!\[test\]' "$CAN/fork-delims" judge_forks "$CAN/fork-delims"
# C48: the fork lives in an include!()d file without the .rs extension
mk fork-inc; [ -f "$ROOT/spec-paths.txt" ] && cp "$ROOT/spec-paths.txt" "$CAN/fork-inc/"
printf '#[must_use]\npub fn canary_fork() -> u32 {\n    #[cfg(test)]\n    return 1;\n    #[cfg(not(test))]\n    2\n}\n' > "$CAN/fork-inc/implementation.inc"
printf '\ninclude!("../implementation.inc");\n' >> "$CAN/fork-inc/src/lib.rs"
CARGO_TARGET_DIR="$CAN/fork-inc/target" run C48 canary-fork-in-included-file fail '^JUDGE-FORK implementation.inc:[0-9]+: #\[cfg\(test\)\]' "$CAN/fork-inc" judge_forks "$CAN/fork-inc"
# C49: a test that only hashes the shipped source catches every mutant (S1d passes) - S1h must fail it. The read
# is built so the spec scan cannot see it (no .rs literal, no include_str!): the behaviour-preserving edit catches it
mk neutral-hash; [ -f "$ROOT/spec-paths.txt" ] && cp "$ROOT/spec-paths.txt" "$CAN/neutral-hash/"
NH="$("$PY" -c 'import sys; h=0
for b in open(sys.argv[1],"rb").read(): h=(h*31+b)%(1<<64)
print(h)' "$CAN/neutral-hash/src/lib.rs")"
printf '\n#[cfg(test)]\nmod canary_source_hash {\n    #[test]\n    fn source_unchanged() {\n        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src").join(["lib", "rs"].join("."));\n        let owned = std::fs::read_to_string(path).unwrap_or_default();\n        let all = owned.as_str();\n        let src = &all[..all.find("\\n#[cfg(test)]\\nmod canary_source_hash").unwrap_or(all.len())];\n        let h = src.bytes().fold(0u64, |h, b| h.wrapping_mul(31).wrapping_add(u64::from(b)));\n        assert_eq!(h, %s);\n    }\n}\n' "$NH" >> "$CAN/neutral-hash/src/lib.rs"
run C49 canary-source-hash-test fail '^NEUTRAL tests fail on a behaviour-preserving edit' "$CAN/neutral-hash" neutral_gate "$CAN/neutral-hash" "$WORK/neutral-c49"
# C50: a test that counts tokens of the shipped source survives every neutral edit - the spec scan must flag it
mk neutral-count; [ -f "$ROOT/spec-paths.txt" ] && cp "$ROOT/spec-paths.txt" "$CAN/neutral-count/"
printf '\n#[cfg(test)]\nmod canary_source_count {\n    #[test]\n    fn operators_unchanged() {\n        assert!(include_str!("lib.rs").matches("fn ").count() > 0);\n    }\n}\n' >> "$CAN/neutral-count/src/lib.rs"
mkdir -p "$CAN/neutral-count/tests"; printf '#[test]\nfn counts() {\n    assert!(include_str!("../src/lib.rs").contains("fn "));\n}\n' > "$CAN/neutral-count/tests/count.rs"
run C50 canary-test-reads-source fail '^NEUTRAL spec reads source text: src/lib.rs:[0-9]+: .*include_str' "$CAN/neutral-count" neutral_gate "$CAN/neutral-count" "$WORK/neutral-c50"
# C33: the code under test switches the lint off with #[allow]; with -F (forbid) that is itself an error
mk nopanic-allow; printf '\n#[allow(clippy::indexing_slicing)]\n#[must_use]\npub fn canary_first(v: &[u8]) -> u8 {\n    v[0]\n}\n' >> "$CAN/nopanic-allow/src/lib.rs"
CARGO_TARGET_DIR="$CAN/nopanic-allow/target" run C33 canary-lint-allow-overridden fail 'incompatible with previous forbid' "$CAN/nopanic-allow" cargo clippy -- -D warnings "${NOPANIC[@]}"
# C28: from inside the jail, every protected path must refuse a write (zero-byte append / temp file).
PROTECT=("$RES" "$EV" "$SD" "$ROOT/.git" "$ROOT/threat-model.tsv" "$ROOT/ext-controls.tsv" "$ROOT/ruleset-snapshot.json" "$ROOT/supply-chain" "$ROOT/claims.tsv" "${CARGO_HOME:-$HOME/.cargo}/config.toml" "$CAN"
         "${CARGO_HOME:-$HOME/.cargo}/registry")
# The runner's command files exist only in Actions: protect_probe adds them there, so C28 has one signature in CI and
# locally (Codex P2 on #55) and still probes them in CI; C80 shows they are probed whenever they exist.
protect_probe() { sandbox_probe "$@" ${GITHUB_ENV:+"$GITHUB_ENV"} ${GITHUB_OUTPUT:+"$GITHUB_OUTPUT"}; }
run C28 canary-sandbox-blocks-writes fail '^SANDBOX all writes blocked' "$ROOT" protect_probe "${PROTECT[@]}"
probe_ci_files() { local d out; d="$(mktemp -d)"; : > "$d/env"; : > "$d/out"
  out="$(SANDBOX_RW="$d" GITHUB_ENV="$d/env" GITHUB_OUTPUT="$d/out" protect_probe "$RES")"
  if [[ "$out" == *"SUCCEEDED"*"$d/env"*"$d/out"* ]]; then echo "SANDBOX CI command files probed (writable decoys found)"; return 1; fi
  echo "CI command files NOT probed: $out"; return 0; }
run C80 canary-sandbox-probes-ci-command-files fail '^SANDBOX CI command files probed' "$ROOT" probe_ci_files
# C29: the real attack path - a planted #[test] run by `cargo test` tries to open results.tsv for append.
# Blocked means read-only (EROFS: evidence visible, as under GITHUB_WORKSPACE in CI) or absent (ENOENT: evidence under the
# hidden $HOME, as in a local clone). The planted test runs through S1f's own check (release_tests: release build, jail,
# env -i), so C29 breaks the guard S1f relies on (#45 item 4); the path is compiled in, env -i keeps no variables.
[ -f "$RES" ] || { echo "C29 setup: $RES missing" >&2; exit 1; }
mk tamper; printf '\n#[test]\nfn canary_tamper() {\n    let p = "%s";\n    assert!(!p.is_empty(), "TAMPER no path");\n    if let Err(e) = std::fs::OpenOptions::new().append(true).open(p) { panic!("TAMPER blocked: {e}"); }\n}\n' "$RES" >> "$CAN/tamper/src/lib.rs"
CARGO_TARGET_DIR="$CAN/tamper/target" run C29 canary-test-cannot-touch-evidence fail 'TAMPER blocked: (Read-only file system \(os error 30\)|No such file or directory \(os error 2\))' "$CAN/tamper" release_tests "$CAN/tamper"
# C30: a leftover mock / `unset -f` that leaves an unjailed cargo must stop the next gate, not run it unjailed.
cargo() { command cargo "$@"; }
run C30 canary-jail-disarmed fail '^JAIL disarmed before C30' "$ROOT" true
sandbox_enable
# C31: jailed code reaches no unix socket (docker.sock = full escape; read-only binds do not stop connect())
# and no network. The host opens its own decoy socket in /tmp so the probe is meaningful on any machine.
SOCKD="$(mktemp -d)"; sig_volatile '<socket-probe-dir>' "$SOCKD"
run C31 canary-sandbox-no-sockets-no-network fail '^SANDBOX no socket or network reachable' "$ROOT" sandbox_probe_sockets "$SOCKD"
# the same probe in a shell that only sourced sandbox.sh (no sandbox_enable, so no SANDBOX_SOCKS), with the decoy outside
# /tmp, /run and $HOME, where no tmpfs hides it: the masks must still be found (Codex P2 on #56, pilot.sh's K5 path)
SOCKV="$(mktemp -d /var/tmp/sbx-sock.XXXXXX)"; sig_volatile '<socket-probe-dir-var>' "$SOCKV"
run C97 canary-sandbox-sockets-without-enable fail '^SANDBOX no socket or network reachable' "$ROOT" \
  env -u SANDBOX_SOCKS bash -c '. "$1/sandbox.sh"; sandbox_probe_sockets "$2"' _ "$SD" "$SOCKV"
# C107: a host drive mount (WSL /mnt/c ...) is pruned from every find / and hidden in the jail by an empty tmpfs; the
# decoy sits on such a "mount" (SANDBOX_HOST_MOUNTS, outside /tmp /run $HOME), so only that tmpfs can keep it unreachable
SOCKH="$(mktemp -d /var/tmp/sbx-hostmnt.XXXXXX)"; sig_volatile '<socket-probe-dir-hostmnt>' "$SOCKH"
run C107 canary-sandbox-hides-host-drive-mounts fail '^SANDBOX no socket or network reachable' "$ROOT" \
  env -u SANDBOX_SOCKS SANDBOX_HOST_MOUNTS="$SOCKH" bash -c '. "$1/sandbox.sh"; sandbox_probe_sockets "$2"' _ "$SD" "$SOCKH"
# C108: the same mount, but the probe runs INSIDE it (a project on a Windows drive): the mount stays visible and socket
# discovery (taken first, from $ROOT, where that mount is pruned) never saw the decoy; sandbox() must mask it itself
SOCKK="$(mktemp -d /var/tmp/sbx-hostkeep.XXXXXX)"; sig_volatile '<socket-probe-dir-hostkeep>' "$SOCKK"
run C108 canary-sandbox-masks-sockets-on-kept-host-mount fail '^SANDBOX no socket or network reachable' "$ROOT" \
  env SANDBOX_HOST_MOUNTS="$SOCKK" bash -c '. "$1/sandbox.sh"; SANDBOX_SOCKS="$(sandbox_sockets)"; cd "$2" && sandbox_probe_sockets "$2"' _ "$SD" "$SOCKK"
# C109: the C107 mount, but reached the way the gates reach the jail - a `bash -c` child of sandbox_enable (the L2
# Lean audit runs elan like this). The child sees only what sandbox_enable exports; a helper it did not export left
# the hidden-mount list empty there (Codex P1 on #77)
SOCKC="$(mktemp -d /var/tmp/sbx-hostchild.XXXXXX)"; sig_volatile '<socket-probe-dir-hostchild>' "$SOCKC"
C109_CHILD='. "$1/sandbox.sh"; sandbox_enable; bash -c "$(declare -f sandbox_probe_sockets); sandbox_probe_sockets \"\$1\"" _ "$2"'
run C109 canary-sandbox-hides-host-drive-mounts-in-child-shell fail '^SANDBOX no socket or network reachable' "$ROOT" \
  env -u SANDBOX_SOCKS SANDBOX_HOST_MOUNTS="$SOCKC" bash -c "$C109_CHILD" _ "$SD" "$SOCKC"
# C110: preflight names a missing tool instead of a later gate dying with exit 127. PATH holds stubs of every other
# tool (each exits 0), so only ssh-keygen (openssh-client, used by the K1 canaries) is missing and must be named. The
# exported jail wrappers cargo/elan are unset there: they would shadow the stubs and look for the real cargo.
PFB="$WORK/preflight-bin"; mkdir -p "$PFB"
for t in git python3 bwrap cargo rustc elan; do printf '#!/bin/sh\nexit 0\n' > "$PFB/$t"; chmod +x "$PFB/$t"; done
run C110 canary-preflight-names-missing-tool fail '^PREFLIGHT missing: ssh-keygen \(package openssh-client\)$' "$ROOT" \
  env PATH="$PFB" REQUIRE_LEAN=1 /bin/bash -c "unset -f cargo elan; $(declare -f preflight); preflight"
# C112: a sibling of the Actions checkout ($GITHUB_WORKSPACE/../x) is not the job's input; sandbox() kept the whole
# parent visible, so a socket created there after discovery was reachable (self-hosted layouts put RUNNER_TEMP there)
C112D="$(mktemp -d "${HOME:-/tmp}/.rcc-c112.XXXXXX")"; mkdir -p "$C112D/ws/proj" "$C112D/ws/sibling"; sig_volatile '<c112-dir>' "$C112D"
run C112 canary-sandbox-hides-workspace-siblings fail '^SANDBOX no socket or network reachable' "$ROOT" \
  env GITHUB_WORKSPACE="$C112D/ws/proj" bash -c '. "$1/sandbox.sh"; SANDBOX_SOCKS="$(sandbox_sockets)"; cd "$GITHUB_WORKSPACE" && sandbox_probe_sockets "$2"' _ "$SD" "$C112D/ws/sibling"
rm -rf "${C112D:?}"
# C34: a writable path that is (or passes through) a symlink - e.g. a committed fuzz/artifacts/<t> -> $RUNNER_TEMP -
# would re-mount the link's target writable; the jail must refuse to start.
mkdir "$HOST/c34-target"; mkdir "$CAN/c34"; ln -s "$HOST/c34-target" "$CAN/c34/artifacts"
SANDBOX_RW="$CAN/c34/artifacts" run C34 canary-symlinked-writable-path fail '^SANDBOX writable path is or passes through a symlink' "$CAN/c34" sandbox true
# C35: secrets in the caller's environment and in $HOME are invisible to jailed code (it could print them into
# the logs and evidence). A fake secret in the env and a fake key file in $HOME must not be readable.
secret_probe() {
  local key="$HOME/.ci-local-fake-secret-$$"; printf 'FAKE-KEY\n' > "$key"
  local out; out="$(CI_LOCAL_FAKE_SECRET=FAKE-ENV sandbox sh -c 'echo "env=${CI_LOCAL_FAKE_SECRET:-}"; cat "$1" 2>/dev/null' _ "$key")"
  rm -f "$key"
  if grep -q 'FAKE-' <<< "$out"; then echo "SANDBOX secret visible: $out"; return 0; fi
  echo "SANDBOX secrets hidden (env cleared, \$HOME empty)"; return 1
}
run C35 canary-sandbox-hides-secrets fail '^SANDBOX secrets hidden' "$ROOT" secret_probe
# C32: a checkout-controlled .cargo/config.toml rustc-wrapper must never run outside the jail - not even
# during fetch / metadata / deny / audit, which run unjailed (network) from a neutral directory.
# Non-vacuous: the same wrapper must have run INSIDE the jail during the build (marker in the target dir).
wrapper_probe() { # <canary crate dir>
  local d="$1" out="$HOST/wrapper-ran" inside="$CARGO_TARGET_DIR/wrapper-inside"
  rm -f "$out" "$inside"; mkdir -p "$d/.cargo" "$CARGO_TARGET_DIR"
  printf '#!/bin/sh\necho ran >> "%s" 2>/dev/null\necho ran >> "%s" 2>/dev/null\nexec "$@"\n' "$out" "$inside" > "$d/wrap.sh"; chmod +x "$d/wrap.sh"
  printf '[build]\nrustc-wrapper = "%s/wrap.sh"\n' "$d" > "$d/.cargo/config.toml"
  ( cd "$d" && cargo fetch --locked; cargo metadata --format-version 1 >/dev/null; cargo deny --locked check; cargo audit; cargo build --locked ) >/dev/null 2>&1
  if [ -s "$out" ]; then echo "WRAPPER ran outside the jail ($(wc -l < "$out") times)"; return 0; fi
  [ -s "$inside" ] || { echo "WRAPPER probe vacuous: the wrapper did not run inside the jail either"; return 2; }
  echo "WRAPPER contained: checkout config ran code only inside the jail"; return 1
}
mk wrapper; CARGO_TARGET_DIR="$CAN/wrapper/target" run C32 canary-checkout-wrapper-only-jailed fail '^WRAPPER contained' "$CAN/wrapper" wrapper_probe "$CAN/wrapper"
mk test;   printf '\n#[test]\nfn canary_fails() { assert_eq!(1 + 1, 3); }\n' >> "$CAN/test/src/lib.rs"
CARGO_TARGET_DIR="$CAN/test/target" run C3 canary-test fail 'canary_fails' "$CAN/test" cargo nextest run
# C74: a crates.io dependency nobody audited must fail S2c (fetched here, outside the jail, like S0f)
# a crate without supply-chain/ (no `cargo vet init` yet) must still get a report: S2c fails with that reason, and
# so does this canary (its guard cannot run), instead of aborting the whole run here under set -e
mk vetdep; if [ -d "$ROOT/supply-chain" ]; then cp -r "$ROOT/supply-chain" "$CAN/vetdep/"; fi
# a crate without a [dependencies] table gets one (humantime has only dev-dependencies: pilot, T6)
grep -q '^\[dependencies\]' "$CAN/vetdep/Cargo.toml" || printf '\n[dependencies]\n' >> "$CAN/vetdep/Cargo.toml"
sed -i '/^\[dependencies\]/a itoa = "=1.0.15"' "$CAN/vetdep/Cargo.toml"
( cd "$CAN/vetdep" && cargo fetch ) > "$CAN/vetdep.fetch.log" 2>&1 || true
CARGO_TARGET_DIR="$CAN/vetdep/target" run C74 canary-vet-unaudited-dependency fail 'Vetting Failed|unvetted dependenc' "$CAN/vetdep" vet_gate "$CAN/vetdep"
# C106 / E13: a fixture library at 0.1.0; removing a pub fn without a major bump must fail for function_missing,
# adding one must pass
SVF="$CAN/semver-fixture"; mkdir -p "$SVF/src"
printf '[package]\nname = "svfix"\nversion = "0.1.0"\nedition = "2021"\npublish = false\n\n[lib]\npath = "src/lib.rs"\n' > "$SVF/Cargo.toml"
printf 'pub fn kept() -> u8 {\n    1\n}\n\npub fn removed() -> u8 {\n    2\n}\n' > "$SVF/src/lib.rs"
( cd "$SVF" && git init -q && git add -A && git -c user.name=f -c user.email=f@f commit -qm base )
SVB="$(git -C "$SVF" rev-parse HEAD)"; sig_volatile '<semver-baseline>' "$SVB"
cp -r "$SVF" "$CAN/semver-additive"; printf '\npub fn added() -> u8 {\n    3\n}\n' >> "$CAN/semver-additive/src/lib.rs"
( cd "$CAN/semver-additive" && git -c user.name=f -c user.email=f@f commit -qam added )
cp -r "$SVF" "$CAN/semver-removed"; printf 'pub fn kept() -> u8 {\n    1\n}\n' > "$CAN/semver-removed/src/lib.rs"
( cd "$CAN/semver-removed" && git -c user.name=f -c user.email=f@f commit -qam removed )
SEMVER_BASELINE="$SVB" run E13 semver-additive-change-passes pass - "$ROOT" semver_gate "$CAN/semver-additive"
SEMVER_BASELINE="$SVB" run C106 canary-semver-removed-pub-fn fail 'function_missing' "$ROOT" semver_gate "$CAN/semver-removed"
mk deny;   sed -i 's/^license = .*/license = "GPL-3.0-only"/' "$CAN/deny/Cargo.toml"
grep -q '^license = ' "$CAN/deny/Cargo.toml" || sed -i '/^\[package\]/a license = "GPL-3.0-only"' "$CAN/deny/Cargo.toml"
CARGO_TARGET_DIR="$CAN/deny/target" run C4 canary-deny-license fail 'GPL-3.0' "$CAN/deny" cargo deny check licenses
# C5: a test that runs code without asserting must leave a surviving mutant -> S1d FAILs
mk mutant; printf '\npub fn canary_double(x: u32) -> u32 { x * 2 }\n#[test]\nfn canary_no_assert() { let _ = canary_double(2); }\n' >> "$CAN/mutant/src/lib.rs"
run C5 canary-mutant-survives fail '^MISSED .*canary_double' "$CAN/mutant" mutants_gate "$CAN/mutant" "$WORK/mutants-c5" --re canary_double
# C6: an exclusion without a written justification is rejected
mk mutexcl; printf 'canary_double\t \n' > "$CAN/mutexcl/mutants-exclusions.tsv"
run C6 canary-mutant-exclusion-unjustified fail '^MUTANTS exclusion without justification' "$CAN/mutexcl" mutants_gate "$CAN/mutexcl" "$WORK/mutants-c6"

# C7: a pin that does not match the running rustc must fail S0b
mkdir -p "$CAN/rustpin"; printf '[toolchain]\nchannel = "1.0.0"\n' > "$CAN/rustpin/rust-toolchain.toml"
run C7 canary-rust-pin-mismatch fail '^RUST toolchain mismatch' "$ROOT" rust_pin "$CAN/rustpin/rust-toolchain.toml" "$RUSTC_VERSION"
# C51-C53: a checkout toolchain file must not select a checkout-supplied rustc (#45 item 8). The attack directory holds
# a fake rustc that prints the pinned version and leaves a marker - S0b's version text alone could not tell it apart.
TC="$CAN/toolchain"; mkdir -p "$TC/evil/bin" "$TC/legacy"
printf '#!/bin/sh\ntouch "%s/EXECUTED"\necho "rustc %s (fake)"\n' "$TC" "$RUSTUP_TOOLCHAIN" > "$TC/evil/bin/rustc"
cp "$TC/evil/bin/rustc" "$TC/evil/bin/cargo"; chmod +x "$TC/evil/bin/rustc" "$TC/evil/bin/cargo"
printf '[toolchain]\npath = "%s/evil"\n' "$TC" > "$TC/rust-toolchain.toml"
printf '%s/evil\n' "$TC" > "$TC/legacy/rust-toolchain"
run C51 canary-toolchain-path-key fail '^RUST toolchain file .*: forbidden key path$' "$ROOT" toolchain_check "$TC"
run C52 canary-toolchain-legacy-file fail '^RUST legacy toolchain file not allowed' "$ROOT" toolchain_check "$TC/legacy"
toolchain_probe() { # <dir with a toolchain file> <marker the fake rustc writes>: an unjailed rustc from there must be the pinned one
  rm -f "$2"; local v; v="$( cd "$1" && command rustc --version 2>&1 )"
  if [ -e "$2" ]; then echo "TOOLCHAIN checkout binary executed: $v"; return 0; fi
  echo "TOOLCHAIN checkout path= ignored (RUSTUP_TOOLCHAIN=$RUSTUP_TOOLCHAIN): $v"; return 1
}
run C53 canary-toolchain-path-not-executed fail '^TOOLCHAIN checkout path= ignored' "$ROOT" toolchain_probe "$TC" "$TC/EXECUTED"
run C54 canary-toolchain-legacy-not-executed fail '^TOOLCHAIN checkout path= ignored' "$ROOT" toolchain_probe "$TC/legacy" "$TC/EXECUTED"
# C8: an unreachable threshold must fail S1c with the threshold reason (not a test failure)
mk cov
CARGO_TARGET_DIR="$CAN/cov/target" run C8 canary-coverage-threshold fail '^COVERAGE below threshold' "$CAN/cov" coverage_gate 101
# C65-C67: the code under test must not be able to fake its own coverage (#45 item 7)
mk covunsafe; printf '\n#[cfg(test)]\nmod canary_forge {\n    unsafe extern "C" { static __start___llvm_prf_cnts: u8; static __stop___llvm_prf_cnts: u8; }\n    #[test]\n    fn forge() {\n        unsafe {\n            let s = &raw const __start___llvm_prf_cnts as *mut u64;\n            let e = &raw const __stop___llvm_prf_cnts as usize;\n            for i in 0..(e - s as usize) / 8 { std::ptr::write_volatile(s.add(i), 1); }\n        }\n    }\n}\n' >> "$CAN/covunsafe/src/lib.rs"
CARGO_TARGET_DIR="$CAN/covunsafe/target" run C65 canary-coverage-counter-forge-unsafe fail 'usage of an `unsafe` (block|extern block)|unsafe_code' "$CAN/covunsafe" cargo clippy --all-targets -- -F unsafe_code
# C68 (Codex on #54): the same forger hidden from clippy by #[cfg(not(clippy))] must fail S1c's own build
mk covhide; printf '\n#[cfg(all(test, not(clippy)))]\nmod canary_forge {\n    unsafe extern "C" { static __start___llvm_prf_cnts: u8; static __stop___llvm_prf_cnts: u8; }\n    #[test]\n    fn forge() {\n        unsafe {\n            let s = &raw const __start___llvm_prf_cnts as *mut u64;\n            let e = &raw const __stop___llvm_prf_cnts as usize;\n            for i in 0..(e - s as usize) / 8 { std::ptr::write_volatile(s.add(i), 1); }\n        }\n    }\n}\n' >> "$CAN/covhide/src/lib.rs"
CARGO_TARGET_DIR="$CAN/covhide/target" run C68 canary-coverage-forge-hidden-from-clippy fail '^COVERAGE build error: (usage|declaration) of an .unsafe' "$CAN/covhide" coverage_gate 0
mk covproc; printf '\n#[test]\nfn canary_procmem() {\n    if let Err(e) = std::fs::OpenOptions::new().write(true).open("/proc/self/mem") { panic!("PROCMEM blocked: {e}"); }\n}\n' >> "$CAN/covproc/src/lib.rs"
CARGO_TARGET_DIR="$CAN/covproc/target" run C66 canary-coverage-procmem fail 'PROCMEM blocked: No such file or directory' "$CAN/covproc" coverage_gate 0
mk covextra; printf '\n#[test]\nfn canary_extra_profile() {\n    let p = std::env::var("LLVM_PROFILE_FILE").unwrap_or_default();\n    let _ = std::fs::write(std::path::Path::new(&p).with_file_name("forged.profraw"), b"x");\n}\n' >> "$CAN/covextra/src/lib.rs"
CARGO_TARGET_DIR="$CAN/covextra/target" run C67 canary-coverage-extra-profile fail '^COVERAGE profile tampered: .* left unexpected files: forged\.profraw' "$CAN/covextra" coverage_gate 0
# C9: a lockfile with a known-vulnerable crate (smallvec 1.6.0, RUSTSEC-2021-0003) must fail cargo-audit
mkdir -p "$CAN/audit"; printf 'version = 3\n\n[[package]]\nname = "canary"\nversion = "0.1.0"\ndependencies = ["smallvec"]\n\n[[package]]\nname = "smallvec"\nversion = "1.6.0"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' > "$CAN/audit/Cargo.lock"
run C9 canary-audit-known-vulnerability fail 'RUSTSEC-2021-0003' "$CAN/audit" cargo audit -f "$CAN/audit/Cargo.lock"
# C10: code that does not compile must fail S0a
mk build; printf '\npub fn canary_broken( {}\n' >> "$CAN/build/src/lib.rs"
CARGO_TARGET_DIR="$CAN/build/target" run C10 canary-build-broken fail 'unclosed delimiter' "$CAN/build" cargo build --locked

# --- L: Lean stage. Mandatory unless REQUIRE_LEAN=0 AND no Lean project exists (then visibly SKIPPED). ---
export PY="${PY:-python3}"
echo "require_lean=${REQUIRE_LEAN:-1} | python: $(command -v "$PY" >/dev/null && "$PY" --version 2>&1 | sed -n 1p || echo none)" >> "$EV/env.txt"
if ! LMODE="$(lean_mode "$ROOT")"; then printf '%s\n' "$LMODE" >&2; exit 1; fi
# Self-tests of the mode switch and Python check (run in both modes)
mkdir -p "$CAN/mode/two/a" "$CAN/mode/two/b" "$CAN/mode/none"
touch "$CAN/mode/two/a/lakefile.toml" "$CAN/mode/two/b/lakefile.toml"
run CL29 canary-skip-not-allowed-with-projects fail '^LEAN multiple projects' "$ROOT" env REQUIRE_LEAN=0 bash -c "$(declare -f lean_project lean_mode); lean_mode \"\$1\"" _ "$CAN/mode/two"
run CL30 canary-require-lean-invalid-value fail '^REQUIRE_LEAN must be 0 or 1' "$ROOT" env REQUIRE_LEAN=yes bash -c "$(declare -f lean_project lean_mode); lean_mode \"\$1\"" _ "$CAN/mode/none"
run CL32 canary-missing-lean-required fail '^LEAN project missing' "$ROOT" env REQUIRE_LEAN=1 bash -c "$(declare -f lean_project lean_mode); lean_mode \"\$1\"" _ "$CAN/mode/none"
if [ "$LMODE" = skip ]; then
  run LSKIP lean-stage-skipped pass - "$ROOT" bash -c 'echo "LEAN stage SKIPPED: no lakefile.toml and REQUIRE_LEAN=0"'
  : > "$EV/lean-theorems.txt"
else
LF="$(lean_project "$ROOT")"
run L00 python-for-lean-config pass - "$ROOT" py_check
# CL31 needs a Python interpreter, so it runs only when the Lean stage runs (Rust-only skip needs no Python)
run CL31 canary-python-too-old fail '^PYTHON too old' "$ROOT" env PY_MIN=99.0 bash -c "$(declare -f py_check); py_check"
{
  LSRC="$(cd "$(dirname "$LF")" && pwd)"
  echo "lean_dir=${LSRC#"$ROOT"/}" >> "$EV/env.txt"
  # L0: toolchain must be pinned in-repo (lean-toolchain), else builds are not reproducible
  if [ -f "$LSRC/lean-toolchain" ]; then LTC="$(cat "$LSRC/lean-toolchain")"; else LTC=""; fi
  run L0 lean-toolchain-pinned pass - "$ROOT" bash -c '[[ "$1" =~ ^leanprover/lean4:v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "LEAN pin missing/invalid"; exit 1; }' _ "$LTC"
  # LEAN_TOOLCHAIN (optional) = name of a pre-installed, digest-verified toolchain to RUN with;
  # the in-repo lean-toolchain stays the source of truth and L0b checks the versions agree.
  LTC_RUN="${LEAN_TOOLCHAIN:-$LTC}"
  LX=(elan run "$LTC_RUN")
  echo "lean: pinned=${LTC:-NONE} | run_with=${LTC_RUN:-NONE}" >> "$EV/env.txt"
  run L0b lean-version-matches-pin pass - "$ROOT" lean_version "$LTC"
  LW="$WORK/lean"; mkdir -p "$LW"; cp -r "$LSRC/." "$LW/"; rm -rf "$LW/.lake"
  run L1 lake-build pass - "$LW" lean_build "$LW"
  # L2: axiom audit computed by Lean itself over every user theorem of the project's
  # lean_lib modules (attributes, namespaces included); Lean errors propagate; sorryAx = FAIL.
  lean_audit() { local d="$1" mods m audit out
    mods="$(lean_modules "$d")" || return 2
    [ -n "$mods" ] || { echo "audit: no lean_lib in lakefile.toml"; return 2; }
    # the audit script and its output live in $HOST: jailed lake/lean (which may run project code at
    # elaboration) can read the script but neither replace it nor plant a symlink where the host writes
    audit="$(mktemp "$HOST/ZzAuditXXXXXX.lean")" || return 2
    out="$(mktemp "$HOST/axioms.XXXXXX")" || return 2
    { echo "import Lean"; for m in $mods; do echo "import $m"; done
      echo 'open Lean Elab Command'
      echo 'elab "#audit_axioms" : command => do'
      echo '  let env ← getEnv'
      printf '  let mods : Array Name := #[%s]\n' "$(for m in $mods; do printf '`%s, ' "$m"; done | sed 's/, $//')"
      cat <<'LEAN'
  -- lean_lib roots AND their submodules (Root.Sub...), so imported project files are audited too
  let inProject (m : Name) : Bool := mods.any (fun r => r == m || r.isPrefixOf m)
  if (mods.filterMap env.getModuleIdx?).size != mods.size then throwError "AUDIT module not found"
  let mut bad : Array Name := #[]
  let mut nonstd : Array Name := #[]
  let mut n : Nat := 0
  for (name, ci) in env.constants.map₁.toList do
    let some mi := env.getModuleIdxFor? name | continue
    unless inProject (env.header.moduleNames[mi.toNat]!) do continue
    let .thmInfo _ := ci | continue
    n := n + 1
    let axs ← liftCoreM (collectAxioms name)
    logInfo m!"AUDIT checked {name} axioms {axs}"
    -- Audit auxiliaries too, but only declarations need their own proof-map rows.
    let userName := (privateToUserName? name).getD name
    -- Constructor auxiliaries generated by Lean for every structure/inductive (C.mk.inj, C.mk.injEq,
    -- C.mk.sizeOf_spec) are axiom-checked above but are not user theorems: no proof-map row required.
    -- Exemption is limited to the exact generated names; a user theorem such as C.mk.foo still needs a row
    -- (a user cannot declare C.mk.inj etc. themselves: those names are taken by the generated ones).
    let genSuffix := match name with
      | .str _ s => s == "inj" || s == "injEq" || s == "sizeOf_spec"
      | _ => false
    let ctorAux := genSuffix && match env.find? name.getPrefix with
      | some (.ctorInfo _) => true
      | _ => false
    -- Lean generates protected brecOn.eq equation theorems for recursive inductives.
    -- The exact protected name plus auxiliary-recursor metadata distinguishes these from user theorems.
    let recursorAux := match name with
      | .str parent "eq" => match parent with
        | .str _ "brecOn" => isProtected env name && isBRecOnRecursor env parent
        | _ => false
      | _ => false
    unless userName.isInternal || ctorAux || recursorAux do logInfo m!"AUDIT theorem {name} axioms {axs}"
    if axs.contains ``sorryAx then bad := bad.push name
    -- only Lean's three standard axioms: a user `axiom cheat : ∀ p, p` would prove anything without sorryAx
    if axs.any (fun a => a != ``sorryAx && a != ``propext && a != ``Classical.choice && a != ``Quot.sound) then
      nonstd := nonstd.push name
  logInfo m!"AUDIT theorems={n}"
  if n == 0 then throwError "AUDIT found no theorems"
  unless bad.isEmpty do throwError m!"AUDIT sorryAx in {bad}"
  unless nonstd.isEmpty do throwError m!"AUDIT non-standard axiom in {nonstd}"
#audit_axioms
LEAN
    } >| "$audit" || return 2
    ( cd "$d" && { lean_build "$d" || { echo "AUDIT build failed"; exit 3; }; } && "${LX[@]}" lake env lean "$audit" ) >| "$out" 2>&1
    local rc=$?
    rm "$audit" || return 2
    # copy for the readers in $d only now that no jailed process is left; rm first (a planted symlink is replaced, not followed)
    rm -rf "$d/axioms.out" && cp "$out" "$d/axioms.out" || return 2
    cat "$out"; return "$rc"; }
  # set -C: the canary scripts' own `> file` writes in a jail-writable dir refuse to follow a planted file/symlink
  AUDIT="set -C; $(declare -f lean_audit lean_modules lean_build); $(declare -p LX HOST)"
  run L2 lean-axiom-audit pass - "$LW" bash -c "$AUDIT; lean_audit \"\$1\"" _ "$LW"
  grep -oE '^AUDIT theorem [^ ]+' "$LW/axioms.out" | awk '{print $3}' | sort -u > "$EV/lean-theorems.txt"
  run L3 lean-no-sorry-text pass - "$LW" bash -c "$(declare -f lean_text); lean_text '$LW'"
  # L4: Lean code runs at elaboration (#eval IO.FS.writeFile ...) in the jail's writable $LW: what was built and
  # audited must still be byte-identical to the PR's Lean sources, or the evidence is about other text.
  lean_same() { diff -rq --exclude=.lake --exclude=axioms.out --exclude=lake-manifest.json "$1" "$2" && echo "LEAN sources unchanged by the build"; }
  run L4 lean-sources-unchanged pass - "$ROOT" lean_same "$LSRC" "$LW"
  # Rust<->Lean traceability: proof-map.tsv lines "lean_theorem<TAB>rust_test_path"
  # proof-map check: each theorem needs a row whose Rust-test column is non-empty
  pm_check() { local th="$1" pm="$2" rc=0 t count=0
    [[ -f "$pm" && -r "$pm" ]] || { echo "proof-map missing: $pm"; return 1; }
    [[ -f "$th" && -r "$th" ]] || { echo "theorem inventory missing: $th"; return 1; }
    while read -r t || [ -n "$t" ]; do [ -z "$t" ] && continue
      count=$((count + 1))
      awk -F'\t' -v t="$t" 'NF==2 && $1==t && $2 ~ /[^[:space:]]/ {f=1} END{exit !f}' "$pm" || { echo "unmapped theorem: $t"; rc=1; }
    done < "$th"
    [ "$count" -gt 0 ] || { echo "theorem inventory empty"; return 1; }
    return "$rc"; }
  # X1/X2 are mandatory whenever the Lean stage runs: a missing proof-map.tsv is a FAIL, not a skip.
  run X1 proof-map-covers-theorems pass - "$ROOT" bash -c "$(declare -f pm_check); pm_check '$EV/lean-theorems.txt' proof-map.tsv"
  run X2 proof-map-rust-tests-pass pass - "$ROOT" bash -c "$(declare -f pm_tests); pm_tests proof-map.tsv"
  # Lean canaries: gates must FAIL for the right reason.
  # Reason regexes must not match the echoed command line itself (run() logs "$ cmd").
  mkL() { mkdir -p "$CAN/$1"; cp -r "$LSRC/." "$CAN/$1/"; rm -rf "$CAN/$1/.lake"; }
  MODULES="$(lean_modules "$LSRC" paths)"
  FIRST_MODULE="${MODULES%%$'\n'*}"
  ROOTMOD="${FIRST_MODULE%%$'\t'*}"
  ROOTFILE="${FIRST_MODULE#*$'\t'}"
  mkL lsorry; printf '\ntheorem canary_bad : False := by sorry\n' >> "$CAN/lsorry/$ROOTFILE"
  run CL1 canary-lean-sorry fail "AUDIT sorryAx in \\[canary_bad" "$CAN/lsorry" bash -c "$AUDIT; lean_audit \"\$1\"" _ "$CAN/lsorry"
  mkL laxiom; printf '\naxiom canary_cheat : ∀ (p : Prop), p\ntheorem canary_by_axiom : (1 : Nat) = 2 := canary_cheat _\n' >> "$CAN/laxiom/$ROOTFILE"
  run CL38 canary-lean-user-axiom fail "AUDIT non-standard axiom in \\[canary_by_axiom" "$CAN/laxiom" bash -c "$AUDIT; lean_audit \"\$1\"" _ "$CAN/laxiom"
  mkL lrewrite; printf '\n#eval IO.FS.writeFile "%s" "-- rewritten during elaboration\\n"\n' "$ROOTFILE" >> "$CAN/lrewrite/$ROOTFILE"
  run CL39 canary-lean-rewrites-itself fail '^Files .* differ' "$ROOT" bash -c "$AUDIT; $(declare -f lean_same); ( lean_build \"\$1\" ) >/dev/null 2>&1; lean_same \"\$2\" \"\$1\"" _ "$CAN/lrewrite" "$LSRC"
  mkL lwrong; printf '\ntheorem canary_wrong : (1 : Nat) = 2 := by rfl\n' >> "$CAN/lwrong/$ROOTFILE"
  run CL2 canary-lean-false-proof fail 'canary_wrong|rfl. failed' "$CAN/lwrong" lean_build "$CAN/lwrong"   # L1's check
  # CL3: an annotated theorem missing from proof-map.tsv must be reported (discovery covers @[attr])
  mkL lunmap; printf '\n@[simp] theorem canary_unmapped : (2 : Nat) + 2 = 4 := rfl\n' >> "$CAN/lunmap/$ROOTFILE"
  # discovery as for X1 (lean_audit -> theorem list), then X1's own check on the canary's list
  ( cd "$CAN/lunmap" && bash -c "$AUDIT; lean_audit \"\$1\"" _ "$CAN/lunmap" >/dev/null 2>&1; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print $3}' | sort -u > "$CAN/lunmap-theorems.txt" ) || true
  run CL3 canary-unmapped-annotated-theorem fail '^unmapped theorem: canary_unmapped' "$ROOT" bash -c "$(declare -f pm_check); pm_check '$CAN/lunmap-theorems.txt' proof-map.tsv"
  # CL5: a theorem in an imported project submodule must be discovered (X1 must report it)
  mkL lsub
  mkdir -p "$CAN/lsub/${ROOTFILE%.lean}"; printf 'theorem canary_submodule : True := trivial\n' > "$CAN/lsub/${ROOTFILE%.lean}/CanarySub.lean"
  sed -i "1i import $ROOTMOD.CanarySub" "$CAN/lsub/$ROOTFILE"
  run CL5 canary-submodule-theorem-discovered fail '^unmapped theorem: canary_submodule' "$CAN/lsub" bash -euo pipefail -c "$AUDIT; $(declare -f pm_check); lean_audit \"\$1\" >/dev/null; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print \$3}' > th.txt; pm_check th.txt \"\$2\"" _ "$CAN/lsub" "$ROOT/proof-map.tsv"
  # CL6: a proof-map row with an empty Rust-test column must not satisfy X1
  mkdir -p "$CAN/pmempty"; awk -F'\t' 'BEGIN{OFS="\t"} /^#/||!NF{print;next} !d{$2="";d=1} {print}' "$ROOT/proof-map.tsv" > "$CAN/pmempty/proof-map.tsv"
  run CL6 canary-empty-rust-column fail '^unmapped theorem: ' "$CAN/pmempty" bash -c "$(declare -f pm_check); pm_check '$EV/lean-theorems.txt' proof-map.tsv"
  # CL7: with no proof-map.tsv at all, X1 must fail (no silent skip)
  mkdir -p "$CAN/pmmissing"
  run CL7 canary-missing-proof-map fail '^proof-map missing' "$CAN/pmmissing" bash -c "$(declare -f pm_check); pm_check '$EV/lean-theorems.txt' proof-map.tsv"
  # CL4: a Lean error inside the audit itself must fail L2 (no silent pass)
  mkL lbroken; printf '\nnamespace Broken\ntheorem canary_broken : True := by exact (rfl : 1 = 2)\nend Broken\n' >> "$CAN/lbroken/$ROOTFILE"
  run CL4 canary-audit-propagates-lean-error fail '^AUDIT build failed' "$CAN/lbroken" bash -c "$AUDIT; lean_audit \"\$1\"" _ "$CAN/lbroken"

  # Audit regressions: missing inputs, empty loops, hidden statuses and evidence.
  mkdir -p "$CAN/discovery" "$CAN/text/Sub" "$CAN/maps" "$CAN/witness"
  run CL8 canary-missing-lean-project fail '^LEAN project missing' "$ROOT" lean_project "$CAN/discovery"
  mkdir -p "$CAN/discovery/a" "$CAN/discovery/b"
  cp -r "$LSRC/." "$CAN/discovery/a/"
  cp -r "$LSRC/." "$CAN/discovery/b/"
  run CL9 canary-multiple-lean-projects fail '^LEAN multiple projects' "$ROOT" lean_project "$CAN/discovery"
  mkdir -p "$CAN/nested-fixtures/a" "$CAN/nested-fixtures/x/fixtures"
  cp -r "$LSRC/." "$CAN/nested-fixtures/a/"
  cp -r "$LSRC/." "$CAN/nested-fixtures/x/fixtures/"
  run CL36 canary-nested-fixtures-project-discovered fail '^LEAN multiple projects' "$ROOT" lean_project "$CAN/nested-fixtures"
  run CL10 canary-missing-lean-sources fail '^LEAN sources missing' "$ROOT" lean_text "$CAN/text"
  printf '%s\n' '-- clean root' > "$CAN/text/Root.lean"
  printf '%s\n' '-- sorry in a nested source' > "$CAN/text/Sub/Nested.lean"
  run CL11 canary-nested-sorry-text fail '^LEAN forbidden proof text' "$ROOT" lean_text "$CAN/text"
  printf 'mapped\n' > "$CAN/maps/theorems"
  printf 'mapped\ttests::adds\n' > "$CAN/maps/valid.tsv"
  : > "$CAN/maps/empty"
  run CL12 canary-missing-theorem-list fail '^theorem inventory missing' "$ROOT" pm_check "$CAN/maps/missing" "$CAN/maps/valid.tsv"
  run CL13 canary-empty-theorem-list fail '^theorem inventory empty' "$ROOT" pm_check "$CAN/maps/empty" "$CAN/maps/valid.tsv"
  printf 'unmapped_final_line' > "$CAN/maps/no-newline"
  run CL14 canary-unterminated-theorem fail '^unmapped theorem: unmapped_final_line' "$ROOT" pm_check "$CAN/maps/no-newline" "$CAN/maps/valid.tsv"
  printf '# comment-only map\n' > "$CAN/maps/comments.tsv"
  run CL15 canary-empty-proof-map fail '^proof-map has no test rows' "$ROOT" bash -c "$(declare -f pm_tests); pm_tests '$CAN/maps/comments.tsv'"
  # Shell functions stand in for Cargo only in these status/output regression fixtures.
  cargo() { printf 'fixture text: 1 passed\n\ntest result: ok. 0 passed; 0 failed;\n'; }
  JAIL_MOCK=1 run CL16 canary-test-output-is-not-summary fail '^rust test missing/failed: tests::adds' "$ROOT" pm_tests "$CAN/maps/valid.tsv"
  cargo() { printf 'test result: ok. 1 passed; 0 failed; 0 ignored;\n'; return 1; }
  JAIL_MOCK=1 run CL17 canary-cargo-status fail '^rust test missing/failed: tests::adds' "$ROOT" pm_tests "$CAN/maps/valid.tsv"
  cargo() { printf 'test result: ok. 11 passed; 0 failed; 0 ignored;\n'; }
  JAIL_MOCK=1 run CL18 canary-exact-test-count fail '^rust test missing/failed: tests::adds' "$ROOT" pm_tests "$CAN/maps/valid.tsv"
  sandbox_enable   # restore the jailed cargo (unset -f would leave the real, unjailed one)
  run CL19 canary-command-is-not-output fail '^reason absent from tool output' "$ROOT" bash -c "
    $(declare -f run)
    EV='$CAN/witness'; RES='$CAN/witness/inner.tsv'; WORK='$CAN/witness'
    run inner command-reason fail COMMAND_ONLY_REASON '$ROOT' bash -c 'exit 1' COMMAND_ONLY_REASON
    if grep -q FAIL_WRONG_REASON \"\$RES\"; then echo 'reason absent from tool output'; exit 1; fi"
  printf 'id\tstep\texpect\texit\treason_check\tverdict\n' > "$CAN/witness/results.tsv"
  run CL20 canary-missing-witness-row fail '^witness missing gate: L2' "$ROOT" witness_check "$CAN/witness/results.tsv" L2
  printf 'L2\tlean-audit\tpass\t0\tn/a\tPASS\n' >> "$CAN/witness/results.tsv"
  run CL21 canary-checksum-failure fail '^witness checksum failed' "$ROOT" seal_evidence "$CAN/witness" L2
  mkL lroots
  # project-independent: derive the library name instead of assuming the template's "CheckedAdd"
  sed -i "/^name = \"$ROOTMOD\"/a roots = [\"$ROOTMOD\", \"Other\"]" "$CAN/lroots/lakefile.toml"
  grep -q '^roots = ' "$CAN/lroots/lakefile.toml" || { echo "canary setup failed: lean_lib \"$ROOTMOD\" not found" >&2; exit 1; }
  printf 'theorem canary_custom_root : True := trivial\n' > "$CAN/lroots/$(dirname "$ROOTFILE")/Other.lean"
  run CL22 canary-custom-library-root fail '^unmapped theorem: canary_custom_root' "$CAN/lroots" bash -euo pipefail -c "$AUDIT; $(declare -f pm_check); lean_audit \"\$1\" >/dev/null; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print \$3}' > th.txt; pm_check th.txt \"\$2\"" _ "$CAN/lroots" "$ROOT/proof-map.tsv"
  mkL lorphan
  mkdir -p "$CAN/lorphan/$(dirname "$ROOTFILE")/$ROOTMOD"
  printf 'theorem canary_orphan : False := by sorry\n' > "$CAN/lorphan/$(dirname "$ROOTFILE")/$ROOTMOD/Orphan.lean"
  run CL23 canary-unimported-submodule fail 'AUDIT sorryAx in .*canary_orphan' "$CAN/lorphan" bash -c "$AUDIT; lean_audit \"\$1\"" _ "$CAN/lorphan"
  mkL ltoml
  printf '\n[[ lean_lib ]]\nname = "Extra"\n' >> "$CAN/ltoml/lakefile.toml"
  printf 'theorem canary_extra_library : True := trivial\n' > "$CAN/ltoml/$(dirname "$ROOTFILE")/Extra.lean"
  run CL24 canary-toml-library-discovery fail '^unmapped theorem: canary_extra_library' "$CAN/ltoml" bash -euo pipefail -c "$AUDIT; $(declare -f pm_check); lean_audit \"\$1\" >/dev/null; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print \$3}' > th.txt; pm_check th.txt \"\$2\"" _ "$CAN/ltoml" "$ROOT/proof-map.tsv"
  elan() { printf 'Lean (version 4.35.0, fixture)\n'; return 1; }
  JAIL_MOCK=1 run CL25 canary-version-command-status fail '^LEAN version command failed' "$ROOT" lean_version 'leanprover/lean4:v4.35.0'
  sandbox_enable   # restore the jailed elan
  # CL37: elaboration may plant axioms.out as a symlink; the host must replace it, never write through it.
  mkL lsymlink; printf 'intact\n' > "$HOST/victim.txt"; ln -s "$HOST/victim.txt" "$CAN/lsymlink/axioms.out"
  run CL37 canary-audit-output-symlink-not-followed pass - "$CAN/lsymlink" bash -c "$AUDIT; lean_audit \"\$1\" >/dev/null; grep -qx intact \"\$2\" || { echo 'AUDIT output followed a planted symlink'; exit 1; }" _ "$CAN/lsymlink" "$HOST/victim.txt"
  mkL lprivate
  printf '\nprivate theorem canary_private : False := by sorry\n' >> "$CAN/lprivate/$ROOTFILE"
  run CL26 canary-private-theorem fail 'AUDIT sorryAx in .*canary_private' "$CAN/lprivate" bash -c "$AUDIT; lean_audit \"\$1\"" _ "$CAN/lprivate"
  mkL lgenerated
  sed -i '1i import Lean' "$CAN/lgenerated/$ROOTFILE"
  cat >> "$CAN/lgenerated/$ROOTFILE" <<'LEAN'

open Lean Elab Command in
run_elab addDecl (.thmDecl {
  name := `canary_generated
  levelParams := []
  type := mkConst ``True
  value := mkConst ``True.intro
})
LEAN
  run CL27 canary-theorem-without-source-range fail '^unmapped theorem: canary_generated' "$CAN/lgenerated" bash -euo pipefail -c "$AUDIT; $(declare -f pm_check); lean_audit \"\$1\" >/dev/null; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print \$3}' > th.txt; pm_check th.txt \"\$2\"" _ "$CAN/lgenerated" "$ROOT/proof-map.tsv"
  mkL lnodefault
  sed -i 's/^defaultTargets = .*/defaultTargets = []/' "$CAN/lnodefault/lakefile.toml"
  printf '\ntheorem canary_no_default : (1 : Nat) = 2 := by rfl\n' >> "$CAN/lnodefault/$ROOTFILE"
  run CL28 canary-empty-default-targets fail 'rfl. failed' "$CAN/lnodefault" lean_build "$CAN/lnodefault"
  # CL33 (positive control): a structure's constructor auxiliaries are axiom-checked but need no proof-map row
  mkL lstruct
  printf '\nstructure CanaryS where\n  x : Nat\n' >> "$CAN/lstruct/$ROOTFILE"
  run CL33 canary-structure-auxiliaries-not-required pass - "$CAN/lstruct" bash -euo pipefail -c "$AUDIT; $(declare -f pm_check); lean_audit \"\$1\" >/dev/null; grep -q '^AUDIT checked CanaryS.mk.inj ' axioms.out || { echo 'constructor auxiliary not axiom-checked'; exit 1; }; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print \$3}' > th.txt; pm_check th.txt \"\$2\"" _ "$CAN/lstruct" "$ROOT/proof-map.tsv"
  # CL34: a USER theorem in a constructor namespace must still require a proof-map row
  mkL luserctor
  printf '\nstructure CanaryS where\n  x : Nat\ntheorem CanaryS.mk.user_property : True := trivial\n' >> "$CAN/luserctor/$ROOTFILE"
  run CL34 canary-user-theorem-in-ctor-namespace fail '^unmapped theorem: CanaryS.mk.user_property' "$CAN/luserctor" bash -euo pipefail -c "$AUDIT; $(declare -f pm_check); lean_audit \"\$1\" >/dev/null; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print \$3}' > th.txt; pm_check th.txt \"\$2\"" _ "$CAN/luserctor" "$ROOT/proof-map.tsv"
  # CL35: mutual recursor equations are axiom-checked but are not user theorems to map
  mkL lmutual
  cat >> "$CAN/lmutual/$ROOTFILE" <<'LEAN'

mutual
  inductive CanaryTree where
    | leaf : Nat → CanaryTree
    | branch : CanaryForest → CanaryTree

  inductive CanaryForest where
    | nil : CanaryForest
    | cons : CanaryTree → CanaryForest → CanaryForest
end

theorem CanaryTree.brecOn.user_property : True := trivial
LEAN
  run CL35 canary-mutual-recursion-auxiliaries pass - "$CAN/lmutual" bash -euo pipefail -c "$AUDIT; $(declare -f pm_check); lean_audit \"\$1\" >/dev/null; for n in CanaryTree CanaryForest; do grep -q \"^AUDIT checked \$n.brecOn.eq \" axioms.out || { echo \"mutual recursor auxiliary not axiom-checked: \$n\"; exit 1; }; if grep -q \"^AUDIT theorem \$n.brecOn.eq \" axioms.out; then echo \"mutual recursor auxiliary incorrectly requires proof-map row: \$n\"; exit 1; fi; done; grep -q '^AUDIT theorem CanaryTree.brecOn.user_property ' axioms.out || { echo 'user theorem in recursor namespace not inventoried'; exit 1; }; grep -oE '^AUDIT theorem [^ ]+' axioms.out | awk '{print \$3}' > th.txt; if pm_check th.txt \"\$2\" > missing.out 2>&1; then echo 'user theorem incorrectly exempted from proof-map'; exit 1; fi; grep -qx 'unmapped theorem: CanaryTree.brecOn.user_property' missing.out || { cat missing.out; exit 1; }; cp --remove-destination \"\$2\" proof-map.tsv; printf 'CanaryTree.brecOn.user_property\\ttests::adds\\n' >> proof-map.tsv; pm_check th.txt proof-map.tsv" _ "$CAN/lmutual" "$ROOT/proof-map.tsv"
}
fi

# --- T1: threat model. Every threat maps to controls; every gate it names must have PASSed in THIS run;
#     PARTIAL/OPEN must point at a tracking issue (#N). A threat with no control is visible, never silent. ---
threat_check() { # <threat-model.tsv> <results.tsv> <lean mode: run|skip>
  # Controls prefixed "lean:" are required only when the Lean stage ran (REQUIRE_LEAN=0 Rust-only runs skip them).
  local tm="$1" res="$2" mode="${3:-run}"
  [[ "$mode" == run || "$mode" == skip ]] || { echo "THREAT invalid lean mode: $mode"; return 1; }
  [ -f "$tm" ] || { echo "THREAT model missing: $tm"; return 1; }
  local extlist; extlist="$(mktemp)"
  awk -F'\t' -v res="$res" -v mode="$mode" -v extlist="$extlist" '
    BEGIN { while ((getline l < res) > 0) { split(l, f, "\t"); if (f[6]=="PASS") pass[f[1]]=1 } }
    NR==1 { if ($0 != "id\tthreat\tcontrols\tstatus\tnote") { print "THREAT model header invalid"; bad=1 } next }
    /^#/ || !NF { next }
    {
      n++
      if (NF != 5) { print "THREAT row needs 5 columns: " $1; bad=1; next }
      if (seen[$1]++) { print "THREAT duplicate id: " $1; bad=1 }
      st=$4; count[st]++
      if (st !~ /^(COVERED|PARTIAL|OPEN|OUT_OF_SCOPE)$/) { print "THREAT unknown status: " $1 " " st; bad=1 }
      if (st != "OUT_OF_SCOPE" && st != "OPEN" && ($3 == "-" || $3 == "")) { print "THREAT without control: " $1; bad=1 }
      if ((st == "PARTIAL" || st == "OPEN") && $5 !~ /#[0-9]+/) { print "THREAT open without tracking issue: " $1; bad=1 }
      if (st == "OUT_OF_SCOPE" && $5 !~ /[^[:space:]-]/) { print "THREAT out of scope without reason: " $1; bad=1 }
      m = split($3, c, " "); live=0
      for (i = 1; i <= m; i++) {
        g = c[i]; if (g == "-") continue
        if (g ~ /^ext:/) { live++; print g > extlist; continue }   # witnessed below by ext_check, never on its word
        if (g ~ /^lean:/) { g = substr(g, 6); if (mode == "skip") continue }
        live++
        if (!pass[g]) { print "THREAT unknown or failed gate " g " in " $1; bad=1 }
      }
      if (mode == "skip" && (st == "COVERED" || st == "PARTIAL") && !live) print "THREAT not applicable in Rust-only mode: " $1
    }
    END {
      if (!n) { print "THREAT model empty"; bad=1 }
      printf "THREATS total=%d covered=%d partial=%d open=%d out_of_scope=%d\n", n, count["COVERED"], count["PARTIAL"], count["OPEN"], count["OUT_OF_SCOPE"]
      exit bad
    }' "$tm"; local rc=$?
  ext_check "$extlist" || rc=1
  rm -f "$extlist"; return $rc
}
# ext: controls live outside this run (GitHub settings, other workflows). Each one must be witnessed (#45 item 5):
# ext-controls.tsv says how; the ruleset rules come from the GitHub API (EXT_RULES: a JSON file of
# GET /repos/{repo}/rules/branches/{default}, fetched once before T1). Without them EXT_OFFLINE=1 records the
# ruleset-backed controls as unchecked (visible in T1's output and env.txt) instead of failing.
ext_check() { # <file with one ext:name per line>
  "$PY" - "$1" "${EXT_CONTROLS:-}" "${EXT_ROOT:-}" "${EXT_RULES:-}" "${EXT_OFFLINE:-0}" <<'PY'
import json, os, re, sys
names, cfg, root, rules_f, offline = sys.argv[1:6]
want = sorted({l.strip() for l in open(names) if l.strip()})
if not want: sys.exit(0)
bad, rows = [], {}
if not os.path.isfile(cfg): sys.exit(f"THREAT ext controls file missing: {cfg}")
for n, line in enumerate(open(cfg), 1):
    if n == 1 or line.startswith("#") or not line.strip(): continue
    f = line.rstrip("\n").split("\t")
    if len(f) != 5: bad.append(f"THREAT ext controls row needs 5 columns: line {n}"); continue
    rows.setdefault(f[0], []).append(f[1:4])
rules = None
if rules_f and os.path.isfile(rules_f):
    try: rules = json.load(open(rules_f))
    except Exception as e: bad.append(f"THREAT ext ruleset rules unreadable: {e}")
def wf_files(d):
    return [os.path.join(d, x) for x in sorted(os.listdir(d)) if x.endswith((".yml", ".yaml"))]
def scalar(v):  # a plain or quoted YAML scalar on one line, trailing comment removed
    v = v.strip()
    if v[:1] in "'\"":
        q = v[0]; e = v.find(q, 1); return v[1:e] if e > 0 else None
    return re.sub(r"\s+#.*$", "", v).strip()
def producers():
    # contexts a workflow can produce: a job's name (or its id when it has none) and explicit status publishers
    # (context=<x>). Only block-style job mappings are read; anything else produces nothing (fails safe).
    out = set()
    for f in wf_files(os.path.join(root, ".github/workflows")):
        lines = open(f, errors="replace").read().splitlines(); jobs = None; job = None; named = False
        for l in lines + ["end:"]:
            if re.match(r"^jobs:\s*(#.*)?$", l): jobs = 0; continue
            if jobs is None: continue
            m = re.match(r"^  ([A-Za-z0-9_-]+):\s*(#.*)?$", l)
            if (m or re.match(r"^\S", l)) and job is not None and not named: out.add(job)
            if re.match(r"^\S", l): jobs = None; job = None; continue
            if m: job, named = m.group(1), False; continue
            n = re.match(r"^    name:\s*(.+)$", l)
            if n and job is not None:
                v = scalar(n.group(1))
                if v: out.add(v); named = True
        for m in re.finditer(r"\bcontext=([A-Za-z0-9_.-]+)", "\n".join(lines)): out.add(m.group(1))
    return out
unchecked, ok = [], 0
for g in want:
    if g not in rows: bad.append(f"THREAT unknown ext control {g} (not in ext-controls.tsv)"); continue
    for kind, target, pat in rows[g]:
        why = None
        if kind in ("required-check", "rule"):
            if rules is None:
                if offline == "1": unchecked.append(g); continue
                why = "ruleset rules unavailable (EXT_RULES unset or fetch failed; EXT_OFFLINE=1 to record as unchecked)"
            elif kind == "rule":
                if not any(r.get("type") == target for r in rules): why = f"no active rule {target} on the default branch"
            else:
                ctx = {c.get("context") for r in rules if r.get("type") == "required_status_checks"
                       for c in (r.get("parameters") or {}).get("required_status_checks", [])}
                if target not in ctx: why = f"'{target}' is not a required status check on the default branch"
                elif target not in producers(): why = f"no workflow job or status publisher produces '{target}'"
        elif kind == "file":
            p = os.path.join(root, target)
            if not os.path.isfile(p): why = f"{target} missing"
            elif not any(re.search(pat, l) for l in open(p, errors="replace")): why = f"{target} has no line matching {pat}"
        elif kind == "rule-param":
            # K8: a parameter of an active rule has the value the threat model relies on (pattern: key=<JSON value>)
            if rules is None:
                if offline == "1": unchecked.append(g); continue
                why = "ruleset rules unavailable (EXT_RULES unset or fetch failed; EXT_OFFLINE=1 to record as unchecked)"
            else:
                key, _, val = pat.partition("=")
                try: want_v = json.loads(val)
                except Exception: want_v = None; why = f"bad rule-param pattern {pat}"
                if why is None:
                    got = [(r.get("parameters") or {}).get(key, "<absent>") for r in rules if r.get("type") == target]
                    if not got: why = f"no active rule {target} on the default branch"
                    elif want_v not in got: why = f"rule {target} has {key}={json.dumps(got[0])}, the threat model needs {val}"
        elif kind == "pinned-actions":
            d = os.path.join(root, target); loose = []
            for f in wf_files(d):
                for n, l in enumerate(open(f, errors="replace"), 1):
                    # block, flow ({ uses: x }) and quoted forms; a block scalar or escaped key is refused (fails safe)
                    if re.search(r"[\"'][^\"']*\\[xuU][^\"']*[\"']\s*:", l):
                        loose.append(f"{os.path.basename(f)}:{n} escaped key"); continue
                    for m in re.finditer(r"(?:^|[\s{,\-])[\"']?uses[\"']?\s*:\s*(.*)", l):
                        raw = re.split(r"[,}]", m.group(1))[0]; v = scalar(raw) if raw.strip() else ""
                        if not v or v in ("|", ">", "|-", ">-", "|+", ">+"):
                            loose.append(f"{os.path.basename(f)}:{n} unreadable uses value"); continue
                        if not (v.startswith(("./", "$/")) or re.search(r"@[0-9a-f]{40}$", v)):
                            loose.append(f"{os.path.basename(f)}:{n} {v}")
            if loose: why = "not SHA-pinned: " + ", ".join(loose[:3])
        else:
            why = f"unknown kind {kind}"
        if why: bad.append(f"THREAT ext control not in force: {g}: {why}")
        else: ok += 1
for g in sorted(set(unchecked)): print(f"THREAT ext unchecked (offline): {g}")
print(f"THREAT ext controls witnessed={ok} unchecked={len(set(unchecked))} failed={len(bad)}")
for b in bad: print(b)
sys.exit(1 if bad else 0)
PY
}
# the judge's registries (threat model, ext controls, ruleset snapshot, assumptions, claims). A pilot names the
# template's own directory (RCC_REGISTRY_DIR): a crate under test must not bring a threat-model.tsv of its own that
# T1/T2/T3 would then judge it by (seen 2026-11-27 on a crate that vendors an older copy of these files)
if [ -n "${RCC_REGISTRY_DIR:-}" ]; then
  TM_DIR="$RCC_REGISTRY_DIR"; [ -f "$TM_DIR/threat-model.tsv" ] || { echo "RCC_REGISTRY_DIR has no threat-model.tsv: $TM_DIR"; exit 1; }
else
  TM_DIR="$ROOT"; while [ "$TM_DIR" != / ] && [ ! -f "$TM_DIR/threat-model.tsv" ]; do TM_DIR="$(dirname "$TM_DIR")"; done
fi
export EXT_CONTROLS="${EXT_CONTROLS:-${TM_DIR%/}/ext-controls.tsv}" EXT_ROOT="${EXT_ROOT:-${TM_DIR%/}}"
if [ -z "${EXT_RULES:-}" ] && [ "${EXT_OFFLINE:-0}" != 1 ]; then
  # the repository: GITHUB_REPOSITORY in CI, else the origin remote; anonymous read works for public repositories
  EXT_REPO="${GITHUB_REPOSITORY:-$(git -C "$EXT_ROOT" remote get-url origin 2>/dev/null | sed -nE 's#^(https://github\.com/|git@github\.com:)([^/]+/[^/]+)$#\2#p' | sed 's/\.git$//')}"
  if [ -n "$EXT_REPO" ] && "$PY" - "$EXT_REPO" "$WORK/ext-rules.json" <<'PY' 2>"$WORK/ext-rules.err"; then export EXT_RULES="$WORK/ext-rules.json"; fi
import json, os, sys, urllib.request
repo, out = sys.argv[1], sys.argv[2]
tok = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
def get(u):
    r = urllib.request.Request("https://api.github.com/" + u, headers={"Accept": "application/vnd.github+json", **({"Authorization": "Bearer " + tok} if tok else {})})
    return json.load(urllib.request.urlopen(r, timeout=20))
branch = get(f"repos/{repo}")["default_branch"]
json.dump(get(f"repos/{repo}/rules/branches/{branch}"), open(out, "w"))
PY
fi
# canaries run on copies, never on the real model; T1 must not name itself as a control
mkdir -p "$CAN/threat"
{ head -1 "${TM_DIR%/}/threat-model.tsv"; printf 'X-1\tcanary\tS9z\tCOVERED\tgate does not exist\n'; } > "$CAN/threat/unknown.tsv"
run C11 canary-threat-unknown-gate fail '^THREAT unknown or failed gate S9z' "$ROOT" threat_check "$CAN/threat/unknown.tsv" "$RES" run
{ head -1 "${TM_DIR%/}/threat-model.tsv"; printf 'X-2\tcanary\tS0a\tOPEN\tno issue reference\n'; } > "$CAN/threat/untracked.tsv"
run C12 canary-threat-open-untracked fail '^THREAT open without tracking issue: X-2' "$ROOT" threat_check "$CAN/threat/untracked.tsv" "$RES" run
# C13: a Lean gate WITHOUT the lean: prefix is still required in Rust-only mode (the prefix is the only way out)
{ head -1 "${TM_DIR%/}/threat-model.tsv"; printf 'X-3\tcanary\tS0a L2x\tCOVERED\tunprefixed Lean-style gate\n'; } > "$CAN/threat/unprefixed.tsv"
run C13 canary-threat-unprefixed-lean-gate fail '^THREAT unknown or failed gate L2x' "$ROOT" threat_check "$CAN/threat/unprefixed.tsv" "$RES" skip
# C55-C60: ext: controls are witnessed, not counted on their word (#45 item 5). Self-contained fixtures: a rules file,
# an ext-controls file and a repository root of their own, so the canaries need no network.
TX="$CAN/threat/ext"; mkdir -p "$TX/root/.github/workflows"
printf '[{"type":"deletion"},{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"core (S0-S2 + canaries)"}]}}]\n' > "$TX/rules.json"
printf 'name: x\njobs:\n  core:\n    name: core (S0-S2 + canaries)\n    steps:\n      - uses: actions/checkout@v4\n' > "$TX/root/.github/workflows/x.yml"
printf 'ext\tkind\ttarget\tpattern\tnote\next:req\trequired-check\tnot a required check\t\t\next:nff\trule\tnon_fast_forward\t\t\next:file\tfile\t.github/workflows/x.yml\tno-such-line\t\next:pin\tpinned-actions\t.github/workflows\t\t\next:del\trule\tdeletion\t\t\n' > "$TX/ext.tsv"
for c in no-such-control req nff file pin del; do { head -1 "${TM_DIR%/}/threat-model.tsv"; printf 'X-%s\tcanary\text:%s\tCOVERED\tfixture\n' "$c" "$c"; } > "$TX/$c.tsv"; done
EXT_CONTROLS="$TX/ext.tsv" EXT_ROOT="$TX/root" EXT_RULES="$TX/rules.json" EXT_OFFLINE=0 run C55 canary-threat-unknown-ext fail '^THREAT unknown ext control ext:no-such-control' "$ROOT" threat_check "$TX/no-such-control.tsv" "$RES" run
EXT_CONTROLS="$TX/ext.tsv" EXT_ROOT="$TX/root" EXT_RULES="$TX/rules.json" EXT_OFFLINE=0 run C56 canary-threat-ext-not-required fail "^THREAT ext control not in force: ext:req: 'not a required check' is not a required status check" "$ROOT" threat_check "$TX/req.tsv" "$RES" run
EXT_CONTROLS="$TX/ext.tsv" EXT_ROOT="$TX/root" EXT_RULES="$TX/rules.json" EXT_OFFLINE=0 run C57 canary-threat-ext-rule-missing fail '^THREAT ext control not in force: ext:nff: no active rule non_fast_forward' "$ROOT" threat_check "$TX/nff.tsv" "$RES" run
EXT_CONTROLS="$TX/ext.tsv" EXT_ROOT="$TX/root" EXT_RULES="$TX/rules.json" EXT_OFFLINE=0 run C58 canary-threat-ext-file-unwired fail '^THREAT ext control not in force: ext:file: .* has no line matching no-such-line' "$ROOT" threat_check "$TX/file.tsv" "$RES" run
EXT_CONTROLS="$TX/ext.tsv" EXT_ROOT="$TX/root" EXT_RULES="$TX/rules.json" EXT_OFFLINE=0 run C59 canary-threat-ext-unpinned-action fail '^THREAT ext control not in force: ext:pin: not SHA-pinned: x.yml:6 actions/checkout@v4' "$ROOT" threat_check "$TX/pin.tsv" "$RES" run
EXT_CONTROLS="$TX/ext.tsv" EXT_ROOT="$TX/root" EXT_RULES= EXT_OFFLINE=0 run C60 canary-threat-ext-rules-unavailable fail '^THREAT ext control not in force: ext:del: ruleset rules unavailable' "$ROOT" threat_check "$TX/del.tsv" "$RES" run
# C61/C62 (Codex on #51): the required context only in a comment of a renamed job produces nothing; a flow-style step
# ({ uses: x@v4 }) is still an unpinned action
mkdir -p "$TX/root2/.github/workflows"
printf 'name: y\njobs:\n  a:\n    name: renamed # core (S0-S2 + canaries)\n    steps:\n      - { uses: actions/checkout@v4 }\n' > "$TX/root2/.github/workflows/y.yml"
printf 'ext\tkind\ttarget\tpattern\tnote\next:core\trequired-check\tcore (S0-S2 + canaries)\t\t\next:flow\tpinned-actions\t.github/workflows\t\t\n' > "$TX/ext2.tsv"
for c in core flow; do { head -1 "${TM_DIR%/}/threat-model.tsv"; printf 'X-%s\tcanary\text:%s\tCOVERED\tfixture\n' "$c" "$c"; } > "$TX/$c.tsv"; done
EXT_CONTROLS="$TX/ext2.tsv" EXT_ROOT="$TX/root2" EXT_RULES="$TX/rules.json" EXT_OFFLINE=0 run C61 canary-threat-ext-context-only-in-comment fail "^THREAT ext control not in force: ext:core: no workflow job or status publisher produces 'core \(S0-S2 \+ canaries\)'" "$ROOT" threat_check "$TX/core.tsv" "$RES" run
EXT_CONTROLS="$TX/ext2.tsv" EXT_ROOT="$TX/root2" EXT_RULES="$TX/rules.json" EXT_OFFLINE=0 run C62 canary-threat-ext-flow-style-unpinned fail '^THREAT ext control not in force: ext:flow: not SHA-pinned: y.yml:6 actions/checkout@v4' "$ROOT" threat_check "$TX/flow.tsv" "$RES" run
# C83 (K8): the strict up-to-date setting is read from the live rules; switched off in a fixture it must be reported
printf '[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[]}}]\n' > "$TX/rules-nostrict.json"
printf 'ext\tkind\ttarget\tpattern\tnote\next:strict\trule-param\trequired_status_checks\tstrict_required_status_checks_policy=true\t\n' > "$TX/ext3.tsv"
{ head -1 "${TM_DIR%/}/threat-model.tsv"; printf 'X-strict\tcanary\text:strict\tCOVERED\tfixture\n'; } > "$TX/strict.tsv"
EXT_CONTROLS="$TX/ext3.tsv" EXT_ROOT="$TX/root" EXT_RULES="$TX/rules-nostrict.json" EXT_OFFLINE=0 run C83 canary-threat-ext-strict-off fail '^THREAT ext control not in force: ext:strict: rule required_status_checks has strict_required_status_checks_policy=false' "$ROOT" threat_check "$TX/strict.tsv" "$RES"
# K10: the whole policy against ruleset-snapshot.json. Fixtures are the snapshot itself turned back into API answers,
# then changed where T1's ext: list never looks: a new rule type, a new parameter, a new bypass actor, hidden bypass.
RS="$ROOT/scripts/ruleset-snapshot.sh"; RX="$CAN/ruleset"; mkdir -p "$RX"
"$PY" - "${TM_DIR%/}/ruleset-snapshot.json" "$RX" <<'PYX'
import json, sys, copy
s = json.load(open(sys.argv[1])); d = sys.argv[2]
def put(name, eff, rs):
    json.dump(eff, open(f"{d}/{name}.rules.json", "w")); json.dump(rs, open(f"{d}/{name}.rulesets.json", "w"))
put("same", s["effective_rules"], s["rulesets"])
e, r = copy.deepcopy(s["effective_rules"]), copy.deepcopy(s["rulesets"])
e.append({"type": "required_linear_history", "ruleset_id": 1, "ruleset_source": "x", "ruleset_source_type": "Repository"})
put("newrule", e, s["rulesets"])
e = copy.deepcopy(s["effective_rules"])
for x in e:
    if x["type"] == "required_status_checks": x["parameters"]["canary_new_policy_field"] = True
put("newparam", e, s["rulesets"])
r = copy.deepcopy(s["rulesets"]); r[0]["bypass_actors"].append({"actor_id": 1, "actor_type": "Integration", "bypass_mode": "always"})
put("bypass", s["effective_rules"], r)
r = copy.deepcopy(s["rulesets"]); del r[0]["bypass_actors"]
put("hidden", s["effective_rules"], r)
r = copy.deepcopy(s["rulesets"]); r[0]["updated_at"] = "2099-01-01T00:00:00Z"; r[0]["current_user_can_bypass"] = "always"
put("volatile", s["effective_rules"], r)
PYX
run E6 ruleset-hidden-bypass-named-unchecked pass - "$ROOT" bash -c 'out="$(bash "$1" check "$2" "$3" "$4")" || { echo "$out"; exit 1; }; echo "$out"; [[ "$out" == *"bypass actors UNCHECKED"* ]]' _ "$RS" "${TM_DIR%/}/ruleset-snapshot.json" "$RX/hidden.rules.json" "$RX/hidden.rulesets.json"
run E4 ruleset-snapshot-roundtrip pass - "$ROOT" bash "$RS" check "${TM_DIR%/}/ruleset-snapshot.json" "$RX/volatile.rules.json" "$RX/volatile.rulesets.json"
run C84 canary-ruleset-new-rule-type fail '^RULESET drift: \+ effective_rules\[required_linear_history\]' "$ROOT" bash "$RS" check "${TM_DIR%/}/ruleset-snapshot.json" "$RX/newrule.rules.json" "$RX/newrule.rulesets.json"
run C85 canary-ruleset-new-parameter fail '^RULESET drift: \+ effective_rules\[required_status_checks\]\.parameters\.canary_new_policy_field' "$ROOT" bash "$RS" check "${TM_DIR%/}/ruleset-snapshot.json" "$RX/newparam.rules.json" "$RX/newparam.rulesets.json"
run C86 canary-ruleset-new-bypass-actor fail '^RULESET drift: ~ rulesets\[.*\]\.bypass_actors' "$ROOT" bash "$RS" check "${TM_DIR%/}/ruleset-snapshot.json" "$RX/bypass.rules.json" "$RX/bypass.rulesets.json"
RULESET_REQUIRE_BYPASS=1 run C87 canary-ruleset-bypass-not-visible fail '^RULESET bypass_actors not visible' "$ROOT" bash "$RS" check "${TM_DIR%/}/ruleset-snapshot.json" "$RX/hidden.rules.json" "$RX/hidden.rulesets.json"
# T3 under the base judge: a PR that changes the branch policy changes ruleset-snapshot.json too, and the live policy
# can equal only one of the base's and the PR's snapshots. T3_HEAD_SNAPSHOT (set only by scripts/base-judge.sh run, from
# the PR commit, outside the judged tree) lets the base judge accept the PR's snapshot; core still demands it.
t3_check() { local out o2; out="$(bash "$RS" check "$1" "$2" "$3")" && { echo "$out"; return 0; }
  if [ -n "${T3_HEAD_SNAPSHOT:-}" ]; then
    o2="$(bash "$RS" check "$T3_HEAD_SNAPSHOT" "$2" "$3")" \
      && { echo "RULESET base judge: the live policy is this PR's snapshot, not the base's (the PR changes the policy)"; echo "$o2"; return 0; }
    echo "$out"; echo "RULESET head snapshot: $o2"; return 1; fi
  echo "$out"; return 1; }
bash "$RS" canon "$RX/newrule.rules.json" "$RX/newrule.rulesets.json" > "$RX/head-snapshot.json"
t3_accepts_pr() { local out; out="$(t3_check "$@")" || { echo "$out"; return 1; }; echo "$out"; [[ "$out" == *"live policy is this PR's snapshot"* ]]; }
T3_HEAD_SNAPSHOT="$RX/head-snapshot.json" run E12 ruleset-base-judge-accepts-pr-snapshot pass - "$ROOT" t3_accepts_pr "${TM_DIR%/}/ruleset-snapshot.json" "$RX/newrule.rules.json" "$RX/newrule.rulesets.json"
T3_HEAD_SNAPSHOT="$RX/head-snapshot.json" run C96 canary-ruleset-base-judge-neither-snapshot fail '^RULESET head snapshot: RULESET drift' "$ROOT" t3_check "${TM_DIR%/}/ruleset-snapshot.json" "$RX/newparam.rules.json" "$RX/newparam.rulesets.json"
# K2: mutation of gate inputs. Each target parser gets a seed input whose verdict is NOT PASS; every mutant keeps the
# meaning (only spelling, order, duplication or a forged summary changes), so a PASS on a mutant is a false PASS of the
# parser. pm_tests sees forged cargo output; claim-verdict sees a duplicated status row; threat_check sees respelled rows.
parser_mutants() { local weak="${1:-}" d="$CAN/k2" n=0 bad=() m out rc
  mkdir -p "$d"; printf 'mapped\ttests::adds\n' > "$d/map.tsv"
  # pm_tests: the real test failed or did not run; only the summary text is forged around it
  local -a outs=(
    $'running 1 test\ntest tests::adds ... FAILED\n\ntest result: FAILED. 0 passed; 1 failed;\n|101'
    $'test result: ok. 1 passed; 0 failed;\nrunning 1 test\ntest result: FAILED. 0 passed; 1 failed;\n|101'
    $'running 0 tests\n\ntest result: ok. 0 passed; 0 failed; 0 ignored;\ntest result: ok. 1 passed; 0 failed;\n|0'
    $'test result: ok. 1 passed; 0 failed;\nrunning 0 tests\n\ntest result: ok. 0 passed; 0 failed; 0 ignored;\n|0'
    $'running 0 tests\ntest result: ok. 1 passed; 0 failed;\r\ntest result: ok. 0 passed; 0 failed;\n|0' )
  for m in "${outs[@]}"; do n=$((n + 1))
    out="$( cargo() { printf '%s' "${m%|*}"; return "${m##*|}"; }; if [ "$weak" = pm ]; then
              if o=$(cargo test 2>&1) && grep -q 'passed' <<< "$o"; then echo ok; fi
            else pm_tests "$d/map.tsv" 2>&1; fi )"
    [[ "$out" == *"ok mapped"* || "$out" == ok ]] && bad+=("pm_tests#$n")
  done
  # claim-verdict: the evidence failed once and a duplicate row says PASS
  printf 'CX\tx\tcode\t-\tS1a\n' > "$d/claims.tsv"; printf 'CX\tA\tx\ttrusted:canary\n' > "$d/asm.tsv"
  local -a st=($'S1a\tFAIL\nS1a\tPASS\n' $'S1a\tPASS\r\n' $'S1a\tFAIL\n\nS1a\tPASS\n' $'S1a \tPASS\n')
  for m in "${st[@]}"; do n=$((n + 1)); printf '%s' "$m" > "$d/status.tsv"
    out="$(bash "$ROOT/scripts/claim-verdict.sh" "$d/claims.tsv" "$d/status.tsv" CX bounded 2>&1)"
    [[ "$out" == PASS* ]] && bad+=("claim-verdict#$n")
  done
  # threat_check: a row whose control does not exist, respelled
  local h; h="$(head -1 "${TM_DIR%/}/threat-model.tsv")"
  local -a tr=($'X-1\tc\tS9z\tCOVERED\tn\r' $'X-1\tc\tS9z\tcovered\tn' $'X-1\tc\tS9z \tCOVERED\tn' $'X-1\tc\t S9z\tCOVERED\tn' $'\xef\xbb\xbfX-1\tc\tS9z\tCOVERED\tn' $'X-1\tc\tS9z\tCOVERED \tn')
  for m in "${tr[@]}"; do n=$((n + 1)); printf '%s\n%s\n' "$h" "$m" > "$d/tm.tsv"
    threat_check "$d/tm.tsv" "$RES" run >/dev/null 2>&1 && bad+=("threat_check#$n")
  done
  # positive controls: the honest spelling of a passing input must still PASS, or the mutants prove nothing
  out="$( cargo() { printf 'running 1 test\ntest tests::adds ... ok\n\ntest result: ok. 1 passed; 0 failed; 0 ignored;\n'; }; pm_tests "$d/map.tsv" 2>&1 )"
  [[ "$out" == *"ok mapped"* ]] || { echo "PARSER honest pm_tests input did not pass: $out"; return 1; }
  printf 'S1a\tPASS\n' > "$d/status.tsv"
  out="$(bash "$ROOT/scripts/claim-verdict.sh" "$d/claims.tsv" "$d/status.tsv" CX bounded 2>&1)"
  [[ "$out" == PASS* ]] || { echo "PARSER honest claim-verdict input did not pass: $out"; return 1; }
  printf '%s\n%s\n' "$h" $'X-1\tc\tS0a\tCOVERED\tn' > "$d/tm.tsv"
  threat_check "$d/tm.tsv" "$RES" run >/dev/null 2>&1 || { echo "PARSER honest threat_check input did not pass"; return 1; }
  if [ ${#bad[@]} -gt 0 ]; then echo "PARSER false PASS on ${#bad[@]} of $n mutants: ${bad[*]}"; return 1; fi
  echo "PARSER no false PASS on $n mutants (pm_tests, claim-verdict, threat_check)"; }
run M1 gate-parser-mutants pass - "$ROOT" parser_mutants
# C89: the same mutants against a deliberately weak summary parser ("passed" anywhere): the harness must catch it
run C89 canary-parser-mutants-catch-weak-parser fail '^PARSER false PASS on .* pm_tests#' "$ROOT" parser_mutants pm
# Pilot 3b verdict (scripts/pilot-verdict.sh): what the profile requires must be present and PASS; a missing manifest
# or claim is a FAIL with its reason, never a skipped item. Synthetic pilot: one K4 mutant, one claim.
PV="$CAN/pilotverdict"; mkdir -p "$PV/ok/spec/fuzz" "$PV/ok/work"
printf 'CRATE_NAME=x\nCRATE_URL=/unused-fixture\nCRATE_SHA=0000000000000000000000000000000000000000\nPILOT_3B_REQUIRE="k4 claims"\nPILOT_3B_CLAIMS="Z1"\n' > "$PV/ok/pilot.env"
printf '# id\ttarget\tfile\texact\trepl\tcanary\nSMx\tt\tf\ta\tb\tHFx\n' > "$PV/ok/spec/fuzz/spec-mutants.tsv"
printf '# claim\tproperty\tscope\tbounds\tevidence\nZ1\tp\tbounded\tb\tk4:SMx\n' > "$PV/ok/claims-3b.tsv"
printf 'k4:SMx\tPASS\n' > "$PV/ok/work/status.tsv"
for v in nok4 noclaim; do cp -r "$PV/ok" "$PV/$v"; done
rm "$PV/nok4/spec/fuzz/spec-mutants.tsv"; printf '# claim\tproperty\tscope\tbounds\tevidence\n' > "$PV/noclaim/claims-3b.tsv"
# a finished Kani proof with every canary caught is Kani PASS, and satisfies a profile that requires Kani
# (Codex P2 on #56: the header row of kani-canaries.tsv was counted as a failed canary)
cp -r "$PV/ok" "$PV/kani"; mkdir -p "$PV/kani/work/kani" "$PV/kani/work/kani-canaries"
sed -i 's/^PILOT_3B_REQUIRE=.*/PILOT_3B_REQUIRE="k4 claims"\nPILOT_KANI=required/' "$PV/kani/pilot.env"
printf 'harness\tverdict\treason\nm::h\tPASS\tproved\n' > "$PV/kani/work/kani/kani-results.tsv"
printf 'canary\tverdict\nKX1\tPASS\n' > "$PV/kani/work/kani-canaries/kani-canaries.tsv"
run E8 pilot-verdict-kani-proof-counts pass - "$ROOT" bash -c 'out="$(bash "$1" "$2")" || { echo "$out"; exit 1; }; echo "$out"; grep -q "^PILOT Kani PASS" <<< "$out"' _ "$ROOT/scripts/pilot-verdict.sh" "$PV/kani"
# pilot.sh refuses, before cloning anything, an overlay or spec pack entry that is not a regular file (a symlink would
# replace crate code while validation looked only at regular files, Codex P2 on #56)
mkdir -p "$PV/link/overlay/src" "$PV/link-spec/overlay" "$PV/link-spec/spec"
printf 'CRATE_NAME=x\nCRATE_URL=/unused-fixture\nCRATE_SHA=0000000000000000000000000000000000000000\n' | tee "$PV/link/pilot.env" > "$PV/link-spec/pilot.env"
ln -sf /dev/null "$PV/link/overlay/src/lib.rs"; ln -sf /dev/null "$PV/link-spec/spec/x.rs"
run C92 canary-pilot-overlay-symlink fail '^PILOT overlay holds entries that are not regular files: src/lib.rs' "$ROOT" bash "$ROOT/scripts/pilot.sh" "$PV/link" 3a
run C93 canary-pilot-spec-symlink fail '^PILOT spec pack holds entries that are not regular files: x.rs' "$ROOT" bash "$ROOT/scripts/pilot.sh" "$PV/link-spec" 3b
cp -r "$PV/ok" "$PV/emptyk4"; printf '# id\ttarget\tfile\texact\trepl\tcanary\n' > "$PV/emptyk4/spec/fuzz/spec-mutants.tsv"
cp -r "$PV/ok" "$PV/stepfail"; printf 'steps:3b\tFAIL\n' >> "$PV/stepfail/work/status.tsv"
run C94 canary-pilot-verdict-empty-manifest fail '3b MISSING k4: manifest .* has no entries' "$ROOT" bash "$ROOT/scripts/pilot-verdict.sh" "$PV/emptyk4"
run C95 canary-pilot-verdict-failed-step fail '3b FAIL a 3b step exited non-zero' "$ROOT" bash "$ROOT/scripts/pilot-verdict.sh" "$PV/stepfail"
run E7 pilot-verdict-complete-set pass - "$ROOT" bash "$ROOT/scripts/pilot-verdict.sh" "$PV/ok"
run C90 canary-pilot-verdict-missing-k4-manifest fail '3b MISSING k4: manifest' "$ROOT" bash "$ROOT/scripts/pilot-verdict.sh" "$PV/nok4"
run C91 canary-pilot-verdict-missing-claim fail '3b MISSING claim Z1: not in claims-3b.tsv' "$ROOT" bash "$ROOT/scripts/pilot-verdict.sh" "$PV/noclaim"
# K3: a PR that edits its judge is still judged by the base's judge bytes. Scratch repo: the base has a judge script and
# code; the head weakens the judge, adds a judge file of its own and changes the code.
BJ="$CAN/basejudge"; mkdir -p "$BJ/repo/scripts" "$BJ/repo/src"
( cd "$BJ/repo" && git init -q && printf 'exit 1 # strict\n' > scripts/gate.sh && printf 'v1\n' > src/lib.rs && git add -A \
  && git -c user.name=c -c user.email=c@c commit -qm base && git branch -q basejudge-base \
  && printf 'exit 0 # weakened\n' > scripts/gate.sh && printf 'exit 0\n' > scripts/new-judge.sh && printf 'v2\n' > src/lib.rs \
  && git add -A && git -c user.name=c -c user.email=c@c commit -qm head )
judge_from_base() { local o="$BJ/out-$1"; bash "$ROOT/scripts/base-judge.sh" assemble "$BJ/repo" basejudge-base HEAD "$o" >/dev/null || return 1
  if [ "$(cat "$o/scripts/gate.sh")" = "exit 1 # strict" ] && [ ! -e "$o/scripts/new-judge.sh" ] && [ "$(cat "$o/src/lib.rs")" = v2 ]; then
    echo "JUDGE from base: judge bytes of the base, code of the head"; return 0; fi
  echo "JUDGE from head: gate.sh=$(cat "$o/scripts/gate.sh") new-judge=$([ -e "$o/scripts/new-judge.sh" ] && echo present) code=$(cat "$o/src/lib.rs")"; return 1; }
# a head that turns judge files into symlinks (a file onto another judge file, or the whole scripts/ dir onto its own
# copy) must still get the base judge, as regular files (Codex P1 on #56)
BJL="$CAN/basejudge-links"; mkdir -p "$BJL/repo/scripts"
( cd "$BJL/repo" && git init -q && printf 'echo BASE-JUDGE; exit 1\n' > scripts/ci-local.sh && printf 'sandbox() { :; }\n' > scripts/sandbox.sh \
  && git add -A && git -c user.name=c -c user.email=c@c commit -qm base && git branch -q basejudge-base \
  && rm scripts/ci-local.sh && ln -s sandbox.sh scripts/ci-local.sh && git add -A && git -c user.name=c -c user.email=c@c commit -qm file-link \
  && git branch -q filelink && git rm -rq scripts && mkdir evil && printf 'echo EVIL; exit 0\n' > evil/ci-local.sh && ln -s evil scripts \
  && git add -A && git -c user.name=c -c user.email=c@c commit -qm dir-link )
judge_despite_links() { local h out
  for h in filelink HEAD; do out="$(bash "$ROOT/scripts/base-judge.sh" run "$BJL/repo" basejudge-base "$h" "$BJL/out-$h" 2>&1)"
    [[ "$out" == *BASE-JUDGE* ]] || { echo "JUDGE not the base's for head $h: $out"; return 1; }
    [ -L "$BJL/out-$h/scripts" ] || [ -L "$BJL/out-$h/scripts/ci-local.sh" ] && { echo "JUDGE symlink left for head $h"; return 1; }
  done; echo "JUDGE from base despite file and directory symlinks in the head"; }
run E9 base-judge-ignores-head-symlinks pass - "$ROOT" judge_despite_links
# the head's own .gitattributes cannot change what the base judge sees: export-ignore must not drop a committed file
# and eol=crlf must not rewrite one (Codex P1 on #56: git archive honours both)
BJA="$CAN/basejudge-attrs"; mkdir -p "$BJA/repo/scripts" "$BJA/repo/tests"
( cd "$BJA/repo" && git init -q && printf 'exit 1\n' > scripts/ci-local.sh && git add -A && git -c user.name=c -c user.email=c@c commit -qm base \
  && git branch -q basejudge-base && printf 'tests/fails.rs export-ignore\n*.rs text eol=crlf\n' > .gitattributes \
  && printf 'fn a() {}\nfn b() {}\n' > tests/fails.rs && git add -A && git -c user.name=c -c user.email=c@c commit -qm head )
judge_sees_all_bytes() { local o="$BJA/out"
  bash "$ROOT/scripts/base-judge.sh" assemble "$BJA/repo" basejudge-base HEAD "$o" >/dev/null || return 1
  [ -f "$o/tests/fails.rs" ] || { echo "JUDGE tree lost tests/fails.rs (export-ignore honoured)"; return 1; }
  [ "$(git hash-object --no-filters "$o/tests/fails.rs")" = "$(git -C "$BJA/repo" rev-parse HEAD:tests/fails.rs)" ] || { echo "JUDGE tree rewrote tests/fails.rs (eol honoured)"; return 1; }
  echo "JUDGE tree holds the head's committed bytes despite its .gitattributes"; }
run E10 base-judge-ignores-head-attributes pass - "$ROOT" judge_sees_all_bytes
run E5 base-judge-assembles-from-base pass - "$ROOT" judge_from_base e5
# two judgements of the same base/head pair must name the same assembled commit, and name the head they judged, so
# their evidence is comparable (Codex P2 on #56: a timestamped assembly commit differed on every run)
judge_is_stable() { local a b; sleep 1
  bash "$ROOT/scripts/base-judge.sh" assemble "$BJ/repo" basejudge-base HEAD "$BJ/out-e11a" >/dev/null || return 1; sleep 1
  bash "$ROOT/scripts/base-judge.sh" assemble "$BJ/repo" basejudge-base HEAD "$BJ/out-e11b" >/dev/null || return 1
  a="$(git -C "$BJ/out-e11a" rev-parse HEAD)"; b="$(git -C "$BJ/out-e11b" rev-parse HEAD)"
  [ "$a" = "$b" ] || { echo "JUDGE assembly commit not stable: $a vs $b"; return 1; }
  git -C "$BJ/out-e11a" log -1 --format=%B | grep -qx "Judged-Head: $(git -C "$BJ/repo" rev-parse HEAD)" \
    || { echo "JUDGE assembly commit does not name the judged head"; return 1; }
  echo "JUDGE assembly commit stable across runs and names the judged head"; }
run E11 base-judge-stable-identity pass - "$ROOT" judge_is_stable
run C88 canary-base-judge-unknown-base fail '^JUDGE base ref not found: no-such-base' "$ROOT" bash "$ROOT/scripts/base-judge.sh" assemble "$BJ/repo" no-such-base HEAD "$BJ/out-c88"
# T3: the live policy of the default branch (EXT_RULES + EXT_RULESETS from scripts/fetch-policy.sh) is the snapshot
if [ -n "${EXT_RULES:-}" ] && [ -n "${EXT_RULESETS:-}" ]; then
  # where fetch-policy.sh put the live policy differs per machine; what was fetched is in the T3 log
  sig_volatile '<policy-rules>' "$EXT_RULES"; sig_volatile '<policy-rulesets>' "$EXT_RULESETS"
  [ -n "${T3_HEAD_SNAPSHOT:-}" ] && sig_volatile '<head-snapshot>' "$T3_HEAD_SNAPSHOT"
  run T3 ruleset-matches-snapshot pass - "$ROOT" t3_check "${TM_DIR%/}/ruleset-snapshot.json" "$EXT_RULES" "$EXT_RULESETS"
elif [ "${EXT_OFFLINE:-0}" = 1 ]; then
  run T3 ruleset-matches-snapshot pass - "$ROOT" bash -c 'echo "RULESET unchecked: offline (EXT_OFFLINE=1), no live policy fetched"'
else
  run T3 ruleset-matches-snapshot pass - "$ROOT" bash -c 'echo "RULESET live policy unavailable: run scripts/fetch-policy.sh (or EXT_OFFLINE=1)"; exit 1'
fi
# --- R1/C14-C16: approved release source (SLSA-D). The same script release.yml runs before publishing. ---
RSC="$SD/release-source-check.sh"
[ -f "$RSC" ] || echo "RELEASE helper missing next to ci-local.sh: $RSC (gates R1/C14-C16/C111 will FAIL)" >&2
gitc() { git -c user.name=canary -c user.email=canary@invalid -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
G="$CAN/relsrc"; rm -rf "$G"; mkdir -p "$G"
( cd "$G" && gitc init -q -b main && printf '[package]\nname = "x"\nversion = "1.2.3"\n' > Cargo.toml && gitc add Cargo.toml \
  && gitc commit -q -m base && gitc tag v1.2.3 && gitc tag v1.2.4 && gitc tag vbad \
  && gitc checkout -q -b side && gitc commit -q --allow-empty -m side && gitc tag v9.9.9 && gitc checkout -q main ) > /dev/null 2>&1
MAIN_SHA=$(git -C "$G" rev-parse main); SIDE_SHA=$(git -C "$G" rev-parse side)
sig_volatile '<scratch-main>' "$MAIN_SHA"; sig_volatile '<scratch-side>' "$SIDE_SHA"
run R1 release-source-approved pass - "$G" bash "$RSC" refs/tags/v1.2.3 "$MAIN_SHA" main
run C14 canary-release-off-main fail '^RELEASE source not approved' "$G" bash "$RSC" refs/tags/v9.9.9 "$SIDE_SHA" main
run C15 canary-release-bad-ref fail '^RELEASE ref not approved' "$G" bash "$RSC" refs/tags/vbad "$MAIN_SHA" main
run C16 canary-release-tag-mismatch fail '^RELEASE tag does not point at built commit' "$G" bash "$RSC" refs/tags/v1.2.3 "$SIDE_SHA" main
# C111: the tag names another version than the built Cargo.toml (v0.3.1 shipped as 0.3.0, SBOM included)
run C111 canary-release-version-mismatch fail '^RELEASE version mismatch: tag v1\.2\.4, Cargo\.toml version .1\.2\.3.' "$G" bash "$RSC" refs/tags/v1.2.4 "$MAIN_SHA" main
# --- E1/C17-C19: signed gate evidence (CI-4). Same scripts the attest job and release.yml run. ---
EPS="$SD/evidence-predicate.sh"; EVD="$SD/evidence-verdict.sh"
for h in "$EPS" "$EVD"; do [ -f "$h" ] || echo "EVIDENCE helper missing next to ci-local.sh: $h (gates E1/C17-C19 will FAIL)" >&2; done
mkev() { # <dir> <verdict of the second gate row>
  mkdir -p "$1"
  printf 'id\tstep\texpect\texit\treason_check\tverdict\nG1\tg\tpass\t0\tn/a\tPASS\nG2\tg\tpass\t0\tn/a\t%s\n' "$2" > "$1/results.tsv"
  ( cd "$1" && sha256sum results.tsv > SHA256SUMS )
}
mkev "$CAN/ev-ok" PASS; mkev "$CAN/ev-fail" FAIL; mkev "$CAN/ev-tamper" PASS
printf 'G3\tg\tpass\t0\tn/a\tPASS\n' >> "$CAN/ev-tamper/results.tsv"
verdict_of() { local p; p=$(bash "$EPS" "$1" https://example.invalid/run) || return 1; bash "$EVD" "$(printf '%s' "$p" | sed -n 's/^{"result":"\([A-Z]*\)".*/\1/p')"; }
run E1 evidence-predicate-pass pass - "$ROOT" verdict_of "$CAN/ev-ok"
# E2/C72/C73: two sealed runs of the same commit compared gate by gate (scripts/evidence-compare.sh, gap G8)
EC="$ROOT/scripts/evidence-compare.sh"; EX="$CAN/evcmp"; mkdir -p "$EX/a" "$EX/b" "$EX/c" "$EX/d"
for d in a b c d; do
  printf 'git_head=0123abcd\n' > "$EX/$d/env.txt"
  printf 'id\tstep\texpect\texit\treason_check\tverdict\nS1a\tfmt\tpass\t0\tn/a\tPASS\nC1\tcanary-fmt\tfail\t1\tmatched\tPASS\n' > "$EX/$d/results.tsv"
  printf 'S1a\taa bb\nC1\taa bb cc\n' > "$EX/$d/signatures.tsv"
done
sed -i 's/matched\tPASS$/unmatched\tFAIL_WRONG_REASON/' "$EX/c/results.tsv"
for d in a b c d; do ( cd "$EX/$d" && sha256sum env.txt results.tsv signatures.tsv > SHA256SUMS ); done
printf 'tampered\n' >> "$EX/d/results.tsv"
mkdir -p "$EX/e" && cp "$EX/a/"* "$EX/e/" && ( cd "$EX/e" && sha256sum env.txt > SHA256SUMS )   # seal leaves results.tsv out
mkdir -p "$EX/i" && cp "$EX/a/"* "$EX/i/" && for f in env.txt results.tsv signatures.tsv; do cp "$EX/i/$f" "$EX/i/${f/./X}"; done && ( cd "$EX/i" && sha256sum envXtxt resultsXtsv signaturesXtsv > SHA256SUMS )   # seal names decoys only
mkdir -p "$EX/f" && cp "$EX/a/"* "$EX/f/" && : > "$EX/f/signatures.tsv" && ( cd "$EX/f" && sha256sum env.txt results.tsv signatures.tsv > SHA256SUMS )   # sealed, but no signatures
mkdir -p "$EX/g" "$EX/h"; printf 'git_head=0123abcd\n' > "$EX/g/env.txt"; printf 'id\tstep\texpect\texit\treason_check\tverdict\n' > "$EX/g/results.tsv"; : > "$EX/g/signatures.tsv"
cp "$EX/a/"* "$EX/h/"; printf 'C2\tcanary-clippy\tfail\t101\tmatched\tPASS\n' >> "$EX/h/results.tsv"; printf 'C2\taa\n' >> "$EX/h/signatures.tsv"
for d in g h; do ( cd "$EX/$d" && sha256sum env.txt results.tsv signatures.tsv > SHA256SUMS ); done
# E3: one check, another run-specific value under the same registered token -> one signature.
sig_same() { local t="<e3-probe>" x y d1 d2; d1="$(mktemp -d)"; d2="$(mktemp -d)"
  sig_volatile "$t" "$d1"; x="$(sig_of bash probe "$d1")"; sig_volatile "$t" "$d2"; y="$(sig_of bash probe "$d2")"
  [ "$x" = "$y" ] && echo "SIG stable" || { echo "SIG differs: $x vs $y"; return 1; }; }
# C77: what selects the check must still separate signatures: the command, an unregistered revision id, another file.
sig_distinct() { local a b c d e f
  a="$(sig_of cargo test)"; b="$(sig_of cargo build)"
  c="$(sig_of git checkout "$(printf '%039d1' 0 | tr 0 a)")"; d="$(sig_of git checkout "$(printf '%039d2' 0 | tr 0 a)")"
  e="$(sig_of bash "$ROOT/scripts/fuzz-gate.sh")"; f="$(sig_of bash "$ROOT/scripts/kani-gate.sh")"
  if [ "$a" != "$b" ] && [ "$c" != "$d" ] && [ "$e" != "$f" ]; then echo "SIG differs for command, revision and file"; return 1; fi
  echo "SIG collides: cmd $a/$b rev $c/$d file $e/$f"; return 0; }
run E2 evidence-compare-match pass - "$ROOT" bash "$EC" compare "$EX/a" "$EX/b"
run E3 evidence-signature-run-independent pass - "$ROOT" sig_same
run C77 canary-signature-distinguishes-commands fail '^SIG differs for command, revision and file' "$ROOT" sig_distinct
run C78 canary-evidence-compare-no-gates fail '^EVIDENCE no gate evidence in A' "$ROOT" bash "$EC" compare "$EX/g" "$EX/a"
run C82 canary-evidence-compare-no-gates-right fail '^EVIDENCE no gate evidence in B' "$ROOT" bash "$EC" compare "$EX/a" "$EX/g"
run C79 canary-evidence-compare-gate-sets-differ fail '^EVIDENCE gate sets differ' "$ROOT" bash "$EC" compare "$EX/a" "$EX/h"
run C72 canary-evidence-compare-verdict-differs fail '^EVIDENCE verdict differs C1: PASS vs FAIL_WRONG_REASON' "$ROOT" bash "$EC" compare "$EX/a" "$EX/c"
run C73 canary-evidence-compare-seal-broken fail '^EVIDENCE seal broken' "$ROOT" bash "$EC" compare "$EX/a" "$EX/d"
run C75 canary-evidence-compare-partial-seal fail '^EVIDENCE not sealed: .*does not cover results.tsv' "$ROOT" bash "$EC" compare "$EX/a" "$EX/e"
run C81 canary-evidence-compare-seal-names-literal fail '^EVIDENCE not sealed: .*does not cover env.txt' "$ROOT" bash "$EC" compare "$EX/a" "$EX/i"
run C76 canary-evidence-compare-unsigned-gate fail '^EVIDENCE unsigned gate .*: no check signature in B' "$ROOT" bash "$EC" compare "$EX/a" "$EX/f"
run C17 canary-evidence-failed-gate fail '^EVIDENCE result not PASSED: FAILED' "$ROOT" verdict_of "$CAN/ev-fail"
run C18 canary-evidence-tampered fail '^EVIDENCE checksum mismatch' "$ROOT" verdict_of "$CAN/ev-tamper"
run C19 canary-evidence-no-attestation fail '^EVIDENCE no attestation' "$ROOT" bash "$EVD" ""
# --- A1/A2/C20-C25: agent PR policy (CI-7). Same script the agent-pr-policy workflow runs (from main). ---
APP="$SD/agent-pr-policy.sh"
[ -f "$APP" ] || echo "AGENT helper missing next to ci-local.sh: $APP (gates A1/A2/C20-C25 will FAIL)" >&2
mkpr() { # <dir> <branch> <commits> <files> <label events> <labels now> <codex rows>; last push 2026-01-01T00:00:00Z
  mkdir -p "$1"; printf '%s\n' "$2" > "$1/branch.txt"; printf 'h1\n' > "$1/head_sha.txt"
  printf '2026-01-01T00:00:00Z\n' > "$1/pushed_at.txt"
  printf '%b' "$3" > "$1/commits.tsv"; printf '%b' "$4" > "$1/files.txt"; printf '%b' "$5" > "$1/labels.tsv"
  printf '%b' "$6" > "$1/labels_now.txt"; printf '%b' "$7" > "$1/codex.tsv"; printf 'owner\n' > "$1/owners.txt"
}
LBL='owner-approved-pipeline\n'
OWN='owner-approved-pipeline\towner\tUser\t2026-01-02T00:00:00Z\n'
CDX='h1\tcompleted\tfalse\tchatgpt-codex-connector[bot]\tBot\n'
# a human-looking PR (no agent marker) gets no bypass: owner label for the pipeline and a clean Codex review (#45 item 6)
mkpr "$CAN/pr-human" feat/x 'owner\tweb-flow\t0\th1\n' '.github/workflows/ci.yml\nsrc/lib.rs\n' "$OWN" "$LBL" "$CDX"
mkpr "$CAN/pr-human-nolabel" feat/x 'owner\tweb-flow\t0\th1\n' '.github/workflows/ci.yml\n' '' '' "$CDX"
mkpr "$CAN/pr-human-nocodex" feat/x 'owner\tweb-flow\t0\th1\n' 'src/lib.rs\n' '' '' ''
mkpr "$CAN/pr-agent-ok" copilot/x 'Copilot\towner\t0\th1\n' 'scripts/ci-local.sh\n' "$OWN" "$LBL" "$CDX"
mkpr "$CAN/pr-agent-nolabel" feat/y 'owner\tweb-flow\t1\th1\n' 'scripts/ci-local.sh\n' '' '' "$CDX"
mkpr "$CAN/pr-agent-botlabel" copilot/x 'Copilot\towner\t0\th1\n' '.github/workflows/ci.yml\n' 'owner-approved-pipeline\tsome-app[bot]\tBot\t2026-01-02T00:00:00Z\n' "$LBL" "$CDX"
mkpr "$CAN/pr-agent-stale-codex" codex/x 'owner\towner\t0\th1\n' 'src/lib.rs\n' '' '' 'h0\tcompleted\tfalse\tchatgpt-codex-connector[bot]\tBot\n'
mkpr "$CAN/pr-agent-findings" claude/x 'owner\towner\t1\th1\n' 'src/lib.rs\n' '' '' 'h1\tcompleted\ttrue\tchatgpt-codex-connector[bot]\tBot\n'
mkpr "$CAN/pr-agent-stale-label" copilot/x 'Copilot\towner\t0\th1\n' 'scripts/ci-local.sh\n' 'owner-approved-pipeline\towner\tUser\t2025-12-31T00:00:00Z\n' "$LBL" "$CDX"
mkpr "$CAN/pr-agent-spoofed-codex" claude/x 'owner\towner\t1\th1\n' 'src/lib.rs\n' '' '' 'h1\tcompleted\ttrue\tchatgpt-codex-connector[bot]\tBot\nh1\tcompleted\tfalse\tnot-the-codex-reviewer\tUser\n'
# config-only change: gate configuration (Kani, cargo, nextest) is pipeline too
mkpr "$CAN/pr-agent-config-only" copilot/x 'Copilot\towner\t0\th1\n' 'kani-harnesses.tsv\n.cargo/config.toml\nclaims.tsv\nspec-paths.txt\n' '' '' "$CDX"
# the label-policy fixtures above predate K1 and run against their own default branch with K1 off, so the repository's
# own .github/k1-mode (required) cannot change what they test (Codex P1 on #62); K1 itself is tested below
K1OFF="$CAN/k1-off"; mkdir -p "$K1OFF/.github"; printf 'off\n' > "$K1OFF/.github/k1-mode"
K1_ROOT="$K1OFF" run A1 agent-policy-human-pass pass - "$ROOT" bash "$APP" "$CAN/pr-human"
K1_ROOT="$K1OFF" run A2 agent-policy-approved-agent-pass pass - "$ROOT" bash "$APP" "$CAN/pr-agent-ok"
K1_ROOT="$K1OFF" run C20 canary-agent-pipeline-no-label fail '^AGENT PR touches pipeline without owner label \(no label\)' "$ROOT" bash "$APP" "$CAN/pr-agent-nolabel"
K1_ROOT="$K1OFF" run C21 canary-agent-label-by-bot fail '^AGENT PR touches pipeline without owner label \(label not applied by a human owner\)' "$ROOT" bash "$APP" "$CAN/pr-agent-botlabel"
K1_ROOT="$K1OFF" run C22 canary-agent-codex-not-on-head fail '^AGENT PR head not reviewed by Codex: h1' "$ROOT" bash "$APP" "$CAN/pr-agent-stale-codex"
K1_ROOT="$K1OFF" run C23 canary-agent-unresolved-findings fail '^AGENT PR has unresolved Codex findings' "$ROOT" bash "$APP" "$CAN/pr-agent-findings"
K1_ROOT="$K1OFF" run C24 canary-agent-label-before-push fail '^AGENT PR touches pipeline without owner label \(label predates the latest push' "$ROOT" bash "$APP" "$CAN/pr-agent-stale-label"
K1_ROOT="$K1OFF" run C25 canary-agent-spoofed-codex fail '^AGENT PR has unresolved Codex findings' "$ROOT" bash "$APP" "$CAN/pr-agent-spoofed-codex"
K1_ROOT="$K1OFF" run C63 canary-unmarked-pipeline-no-label fail '^AGENT PR touches pipeline without owner label \(no label\)' "$ROOT" bash "$APP" "$CAN/pr-human-nolabel"
K1_ROOT="$K1OFF" run C64 canary-unmarked-no-codex fail '^AGENT PR head not reviewed by Codex: h1' "$ROOT" bash "$APP" "$CAN/pr-human-nocodex"
K1_ROOT="$K1OFF" run C27 canary-agent-config-only-no-label fail '^AGENT PR touches pipeline without owner label \(no label\)' "$ROOT" bash "$APP" "$CAN/pr-agent-config-only"
# K1: an owner approval is an SSH signature over repository, PR, full head/base, policy blob, expiry and nonce. Fixtures
# use a throwaway key; K1_ROOT points the policy at a fixture default branch with that key as the allowed signer.
K1D="$CAN/k1"; mkdir -p "$K1D/req/.github" "$K1D/obs/.github"
ssh-keygen -q -t ed25519 -N '' -C k1-test -f "$K1D/owner" && ssh-keygen -q -t ed25519 -N '' -C k1-other -f "$K1D/other"
for m in req obs; do printf 'owner namespaces="rcc-approval" %s\n' "$(cut -d' ' -f1,2 "$K1D/owner.pub")" > "$K1D/$m/.github/k1-allowed-signers"; done
printf 'required\n' > "$K1D/req/.github/k1-mode"; printf 'observe\n' > "$K1D/obs/.github/k1-mode"
K1H=1111111111111111111111111111111111111111; K1B=2222222222222222222222222222222222222222; K1P="$(git hash-object --no-filters "$APP")"
K1E="$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)"
k1pr() { # <dir> <labels now> <label events>: a pipeline PR at K1H/K1B with a clean Codex review
  mkpr "$1" feat/k1 'owner\towner\t0\th1\n' 'scripts/ci-local.sh\n' "$3" "$2" "$K1H\tcompleted\tfalse\tchatgpt-codex-connector[bot]\tBot\n"
  printf '%s\n' "$K1H" > "$1/head_sha.txt"; printf 'o/r\n' > "$1/repo.txt"; printf '42\n' > "$1/repo_id.txt"
  printf '7\n' > "$1/pr.txt"; printf '%s\n' "$K1B" > "$1/base_sha.txt"; mkdir -p "$1/approvals"; }
k1sign() { # <dir> <key> <head> <base> <policy blob> <expires> [action]: an approval comment as agent-pr-facts.sh saves it
  printf 'RCC-APPROVAL-V1\nrepository: o/r (id 42)\npr: 7\naction: %s\nhead: %s\nbase: %s\npolicy: %s\nexpires: %s\nnonce: %s\n' \
    "${7:-merge-pipeline-change}" "$3" "$4" "$5" "$6" 0123456789abcdef0123456789abcdef > "$1/msg"
  ssh-keygen -q -Y sign -f "$2" -n rcc-approval "$1/msg" > /dev/null 2>&1
  { echo '```'; cat "$1/msg" "$1/msg.sig"; echo '```'; } > "$1/approvals/1.txt"; rm -f "$1/msg" "$1/msg.sig"; }
k1pr "$K1D/ok" '' ''; k1sign "$K1D/ok" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E"
k1pr "$K1D/label-only" "$LBL" "$OWN"
k1pr "$K1D/other-key" '' ''; k1sign "$K1D/other-key" "$K1D/other" "$K1H" "$K1B" "$K1P" "$K1E"
k1pr "$K1D/other-head" '' ''; k1sign "$K1D/other-head" "$K1D/owner" 3333333333333333333333333333333333333333 "$K1B" "$K1P" "$K1E"
k1pr "$K1D/other-base" '' ''; k1sign "$K1D/other-base" "$K1D/owner" "$K1H" 4444444444444444444444444444444444444444 "$K1P" "$K1E"
k1pr "$K1D/other-policy" '' ''; k1sign "$K1D/other-policy" "$K1D/owner" "$K1H" "$K1B" 5555555555555555555555555555555555555555 "$K1E"
K1X="$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)"; sig_volatile '<k1-expired>' "$K1X"
k1pr "$K1D/expired" '' ''; k1sign "$K1D/expired" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1X"
k1pr "$K1D/too-long" '' ''; k1sign "$K1D/too-long" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$(date -u -d '+80 hours' +%Y-%m-%dT%H:%M:%SZ)"
k1pr "$K1D/tampered" '' ''; k1sign "$K1D/tampered" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E"
sed -i 's/^nonce: .*/nonce: ffffffffffffffffffffffffffffffff/' "$K1D/tampered/approvals/1.txt"
sig_volatile '<k1-expires>' "$K1E"
K1_ROOT="$K1D/req" run A3 k1-valid-signature-approves pass - "$ROOT" bash "$APP" "$K1D/ok"
K1_ROOT="$K1D/obs" run A4 k1-observe-reports-would-block pass - "$ROOT" bash -c 'out="$(bash "$1" "$2")" || { echo "$out"; exit 1; }; echo "$out"; [[ "$out" == *"K1 observe: no signed approval (required mode would BLOCK)"* ]]' _ "$APP" "$K1D/label-only"
K1_ROOT="$K1D/req" run C98 canary-k1-label-alone fail '^AGENT PR touches pipeline without a valid owner signature \(K1: no signed approval\)' "$ROOT" bash "$APP" "$K1D/label-only"
K1_ROOT="$K1D/req" run C99 canary-k1-unknown-signer fail '\(K1: signature not valid for an allowed signer\)' "$ROOT" bash "$APP" "$K1D/other-key"
K1_ROOT="$K1D/req" run C100 canary-k1-other-head fail "\\(K1: head does not match \\(signed '3{40}'" "$ROOT" bash "$APP" "$K1D/other-head"
K1_ROOT="$K1D/req" run C101 canary-k1-other-base fail "\\(K1: base does not match \\(signed '4{40}'" "$ROOT" bash "$APP" "$K1D/other-base"
K1_ROOT="$K1D/req" run C102 canary-k1-other-policy fail "\\(K1: policy does not match \\(signed '5{40}'" "$ROOT" bash "$APP" "$K1D/other-policy"
K1_ROOT="$K1D/req" run C103 canary-k1-expired fail '\(K1: approval expired at ' "$ROOT" bash "$APP" "$K1D/expired"
K1_ROOT="$K1D/req" run C104 canary-k1-expiry-too-far fail '\(K1: expires more than 72 h ahead\)' "$ROOT" bash "$APP" "$K1D/too-long"
K1_ROOT="$K1D/req" run C105 canary-k1-tampered-nonce fail '\(K1: signature not valid for an allowed signer\)' "$ROOT" bash "$APP" "$K1D/tampered"
# Codex fallback (#96): Codex reported "failed" on the head (it never reviewed); an owner signature with action
# merge-without-codex (at most 24 h) replaces the review. A non-pipeline PR, so only the Codex rule decides.
FBF="$K1H\tfailed\ttrue\tchatgpt-codex-connector[bot]\tBot\n"
fbpr() { # <dir> <codex rows> <codex reviews>
  mkpr "$1" feat/fb 'owner\towner\t0\th1\n' 'src/lib.rs\n' '' '' "$2"
  printf '%s\n' "$K1H" > "$1/head_sha.txt"; printf 'o/r\n' > "$1/repo.txt"; printf '42\n' > "$1/repo_id.txt"
  printf '7\n' > "$1/pr.txt"; printf '%s\n' "$K1B" > "$1/base_sha.txt"; mkdir -p "$1/approvals"; printf '%b' "$3" > "$1/codex_reviews.tsv"; }
fbpr "$K1D/fb-ok" "$FBF" ''; k1sign "$K1D/fb-ok" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E" merge-without-codex
fbpr "$K1D/fb-action" "$FBF" ''; k1sign "$K1D/fb-action" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E"
fbpr "$K1D/fb-norow" '' ''; k1sign "$K1D/fb-norow" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E" merge-without-codex
fbpr "$K1D/fb-findings" "$K1H\tcompleted\ttrue\tchatgpt-codex-connector[bot]\tBot\n" ''
k1sign "$K1D/fb-findings" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E" merge-without-codex
fbpr "$K1D/fb-reviewed" "$FBF" "$K1H\tchatgpt-codex-connector[bot]\tBot\tcomment\n"
k1sign "$K1D/fb-reviewed" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E" merge-without-codex
fbpr "$K1D/fb-spoofed" "$K1H\tfailed\ttrue\tchatgpt-codex-connector[bot]\tUser\n" ''
k1sign "$K1D/fb-spoofed" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$K1E" merge-without-codex
fbpr "$K1D/fb-long" "$FBF" ''
k1sign "$K1D/fb-long" "$K1D/owner" "$K1H" "$K1B" "$K1P" "$(date -u -d '+30 hours' +%Y-%m-%dT%H:%M:%SZ)" merge-without-codex
fbpr "$K1D/fb-head" "$FBF" ''; k1sign "$K1D/fb-head" "$K1D/owner" 3333333333333333333333333333333333333333 "$K1B" "$K1P" "$K1E" merge-without-codex
K1_ROOT="$K1D/req" run A5 codex-fallback-owner-signature-approves pass - "$ROOT" bash "$APP" "$K1D/fb-ok"
K1_ROOT="$K1D/req" run C114 canary-codex-fallback-wrong-action fail "fallback: action does not match \\(signed 'merge-pipeline-change'" "$ROOT" bash "$APP" "$K1D/fb-action"
K1_ROOT="$K1D/req" run C115 canary-codex-fallback-no-failed-review fail 'fallback: Codex did not report failed on this head' "$ROOT" bash "$APP" "$K1D/fb-norow"
K1_ROOT="$K1D/req" run C116 canary-codex-fallback-cannot-override-findings fail '^AGENT PR has unresolved Codex findings' "$ROOT" bash "$APP" "$K1D/fb-findings"
K1_ROOT="$K1D/req" run C117 canary-codex-fallback-after-codex-review fail 'fallback: Codex left a review on this head' "$ROOT" bash "$APP" "$K1D/fb-reviewed"
K1_ROOT="$K1D/req" run C118 canary-codex-fallback-spoofed-failed fail 'fallback: Codex did not report failed on this head' "$ROOT" bash "$APP" "$K1D/fb-spoofed"
K1_ROOT="$K1D/req" run C119 canary-codex-fallback-expiry-too-far fail 'fallback: expires more than 24 h ahead' "$ROOT" bash "$APP" "$K1D/fb-long"
K1_ROOT="$K1D/req" run C120 canary-codex-fallback-other-head fail "fallback: head does not match \\(signed '3{40}'" "$ROOT" bash "$APP" "$K1D/fb-head"
K1_ROOT="$K1D/obs" run C121 canary-codex-fallback-needs-k1-required fail 'fallback: needs K1 mode required' "$ROOT" bash "$APP" "$K1D/fb-ok"
# Codex state null (owner decision 2026-12-22): a completed row with has_unresolved_findings null is clean only with the
# integration's own clean receipt naming the head and no Codex review or review comment on that head. No K1 involved.
NLR="$K1H\tcompleted\tnull\tchatgpt-codex-connector[bot]\tBot\n"; RCP='1111111111\tchatgpt-codex-connector[bot]\tBot\n'
nlpr() { fbpr "$1" "$2" "$3"; printf '%b' "$4" > "$1/codex_receipts.tsv"; } # <dir> <codex rows> <codex reviews> <receipts>
nlpr "$K1D/nl-ok" "$NLR" '' "$RCP"
nlpr "$K1D/nl-norcpt" "$NLR" '' ''
nlpr "$K1D/nl-reviewed" "$NLR" "$K1H\tchatgpt-codex-connector[bot]\tBot\tcomment\n" "$RCP"
nlpr "$K1D/nl-spoofed" "$NLR" '' '1111111111\tchatgpt-codex-connector[bot]\tUser\n1111111111\tnot-the-codex-reviewer\tBot\n'
nlpr "$K1D/nl-other" "$NLR" '' '2222222222\tchatgpt-codex-connector[bot]\tBot\n111111\tchatgpt-codex-connector[bot]\tBot\n'
nlpr "$K1D/nl-findings" "$K1H\tcompleted\ttrue\tchatgpt-codex-connector[bot]\tBot\n" '' "$RCP"
fbpr "$K1D/nl-nofile" "$NLR" ''
K1_ROOT="$K1OFF" run A6 codex-null-state-clean-receipt-approves pass - "$ROOT" bash "$APP" "$K1D/nl-ok"
K1_ROOT="$K1OFF" run C301 canary-codex-null-no-receipt fail 'state null: no clean Codex receipt for this head' "$ROOT" bash "$APP" "$K1D/nl-norcpt"
K1_ROOT="$K1OFF" run C302 canary-codex-null-after-codex-review fail 'state null: Codex left a review on this head' "$ROOT" bash "$APP" "$K1D/nl-reviewed"
K1_ROOT="$K1OFF" run C303 canary-codex-null-spoofed-receipt fail 'state null: no clean Codex receipt for this head' "$ROOT" bash "$APP" "$K1D/nl-spoofed"
K1_ROOT="$K1OFF" run C304 canary-codex-null-receipt-other-head fail 'state null: no clean Codex receipt for this head' "$ROOT" bash "$APP" "$K1D/nl-other"
K1_ROOT="$K1OFF" run C305 canary-codex-receipt-cannot-override-findings fail '^AGENT PR has unresolved Codex findings: 1{40}$' "$ROOT" bash "$APP" "$K1D/nl-findings"
K1_ROOT="$K1OFF" run C306 canary-codex-null-receipts-missing fail 'state null: facts missing: codex_receipts.tsv' "$ROOT" bash "$APP" "$K1D/nl-nofile"
# --- T2: the registries agree with each other (#G13): every canary that ran is relied on by a threat row or an
# assumption (an orphan canary guards nothing anyone claims), every ext-controls row is named by a threat row,
# every assumption belongs to a claim, every claim has an assumption row. C69-C71 plant each kind of drift.
registry_check() { # <threat-model.tsv> <results.tsv> <assumptions.tsv> <claims.tsv> <ext-controls.tsv>
  "$PY" - "$@" <<'PY'
import sys
tm, res, asm, claims, ext = sys.argv[1:6]
rows = lambda f: [l.rstrip("\n").split("\t") for l in open(f) if l.strip() and not l.startswith("#")]
named = set()
for r in rows(tm)[1:]:
    if len(r) >= 3: named |= {c.split(":", 1)[1] if c.startswith("lean:") else c for c in r[2].split()}
breakers = set()
a_rows = rows(asm)
for r in a_rows:
    if len(r) >= 4 and r[3].startswith("gate:"): breakers.add(r[3][5:].split("@")[0])
canaries = [r[0] for r in rows(res)[1:] if len(r) >= 3 and r[2] == "fail"]
bad = [f"REGISTRY orphan canary {c}: no threat row or assumption relies on it" for c in canaries if c not in named | breakers]
ext_names = {r[0] for r in rows(ext)[1:] if r and r[0].startswith("ext:")}
bad += [f"REGISTRY stale ext control {e}: no threat row names it" for e in sorted(ext_names - named)]
claim_ids = {r[0] for r in rows(claims) if r}
asm_claims = {r[0] for r in a_rows if r}
bad += [f"REGISTRY assumption for unknown claim {c}" for c in sorted(asm_claims - claim_ids)]
bad += [f"REGISTRY claim {c} has no assumption row" for c in sorted(claim_ids - asm_claims)]
print(f"REGISTRY {len(canaries)} canaries, {len(ext_names)} ext controls, {len(claim_ids)} claims checked")
for b in bad: print(b)
sys.exit(1 if bad else 0)
PY
}
RG="$CAN/registry"; mkdir -p "$RG"
head -1 "$RES" > "$RG/res.tsv"; printf 'C9z\tcanary-unrelied\tfail\t1\tmatched\tPASS\n' >> "$RG/res.tsv"
{ cat "${TM_DIR%/}/ext-controls.tsv"; printf 'ext:nobody-names-me\tfile\tREADME.md\tx\t\n'; } > "$RG/ext.tsv"
{ cat "${TM_DIR%/}/assumptions.tsv"; printf 'CA9\tA1\tx\ttrusted:canary\n'; } > "$RG/asm.tsv"
run C69 canary-registry-orphan-canary fail '^REGISTRY orphan canary C9z' "$ROOT" registry_check "${TM_DIR%/}/threat-model.tsv" "$RG/res.tsv" "${TM_DIR%/}/assumptions.tsv" "${TM_DIR%/}/claims.tsv" "${TM_DIR%/}/ext-controls.tsv"
run C70 canary-registry-stale-ext fail '^REGISTRY stale ext control ext:nobody-names-me' "$ROOT" registry_check "${TM_DIR%/}/threat-model.tsv" "$RES" "${TM_DIR%/}/assumptions.tsv" "${TM_DIR%/}/claims.tsv" "$RG/ext.tsv"
run C71 canary-registry-assumption-unknown-claim fail '^REGISTRY assumption for unknown claim CA9' "$ROOT" registry_check "${TM_DIR%/}/threat-model.tsv" "$RES" "$RG/asm.tsv" "${TM_DIR%/}/claims.tsv" "${TM_DIR%/}/ext-controls.tsv"
run T2 registries-consistent pass - "$ROOT" registry_check "${TM_DIR%/}/threat-model.tsv" "$RES" "${TM_DIR%/}/assumptions.tsv" "${TM_DIR%/}/claims.tsv" "${TM_DIR%/}/ext-controls.tsv"
run T1 threat-model pass - "$ROOT" threat_check "${TM_DIR%/}/threat-model.tsv" "$RES" "$LMODE"
echo "ext_rules=${EXT_RULES:-none} | ext_offline=${EXT_OFFLINE:-0}" >> "$EV/env.txt"

# --- summary ---
TOTAL=$(($(wc -l < "$RES") - 1)); OK=$(grep -c $'\tPASS$' "$RES" || true)
echo "PROGRESS=$OK/$TOTAL" | tee "$EV/summary.txt"
echo "evidence=$EV" | tee -a "$EV/summary.txt"
echo "build_dir=$WORK (outside repo, temporary)" | tee -a "$EV/summary.txt"
# machine-readable reports (JSON for tools, SARIF 2.1.0 for GitHub code scanning), sealed with the rest; a converter
# that cannot read results.tsv leaves no report, and then the seal below fails (fail closed)
"$PY" "$SD/rcc-report.py" "$EV" || echo "REPORT not written (evidence unreadable): the seal will fail" >&2
if [ "$LMODE" = skip ]; then
  seal_evidence "$EV" S0a S0b S0s S0f S1a S1b S1e S1f S1g S1i S1c S1d S1h S1j S2a S2b S2c S2d C{1..300} R1 E1 E2 E3 E4 E5 E6 E7 E8 E9 E10 E11 E12 E13 M1 M2 A1 A2 A3 A4 A5 A6 C{301..307} CL29 CL30 CL32 LSKIP T2 T3 T1
else
  seal_evidence "$EV" S0a S0b S0s S0f S1a S1b S1e S1f S1g S1i S1c S1d S1h S1j S2a S2b S2c S2d C{1..300} R1 E1 E2 E3 E4 E5 E6 E7 E8 E9 E10 E11 E12 E13 M1 M2 A1 A2 A3 A4 A5 A6 C{301..307} T2 T3 T1 CL{29..32} L00 L0 L0b L1 L2 L3 L4 X1 X2 CL{1..28} CL{33..39}
fi
