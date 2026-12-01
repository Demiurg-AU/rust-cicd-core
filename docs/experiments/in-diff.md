# Experiment E-12: `cargo mutants --in-diff` for S1d on pull requests

Registered and run 2026-11-30. Engineering program v1.0, P1 (cost without loss of quality).

## Question

On a pull request, can S1d test only the mutants on changed lines (`--in-diff`) instead of the whole crate, with no
regression that the full run catches getting through?

Falsification criterion, fixed before the run: if any E-1 regression that S1d catches in the full run produces no
mutant to test under `--in-diff`, plain `--in-diff` is rejected as the S1d verdict.

## Run

humantime `76af473` with E-1 variant R4 (commit `966ed71`: `tests/behavior.rs` deleted, 195 lines, no code change),
cargo-mutants 27.1.0, run as a separate Unix user:

```
cargo mutants --list                          # 320 mutants
cargo mutants --list --in-diff ../r4.diff     # INFO Diff changes no Rust source files  (0 mutants)
```

The full run catches R4 (S1d `MISSED src/date.rs:43:9`, 15 or 16 surviving mutants; E-1, Quick Start step 4).

## Result

**Rejected.** A pull request that only deletes or weakens tests changes no mutated line, so `--in-diff` tests nothing
and S1d passes. R4 is the E-1 regression that only S1d catches; with `--in-diff` it would merge.

R9 (a changed comparison in `src/date.rs:172`) changes source lines and would still get mutants on its diff. That
does not save the method: one false PASS is enough.

## What would be needed instead

A variant that falls back to the full run whenever the diff touches test code (`tests/`, `#[cfg(test)]` modules,
`benches/`, `mutants-exclusions.tsv`) or removes lines from a file that holds tests. Its gain is bounded by the S1d share
of a run (179 s of 288 s on `v0.3.0`, 39–54 % less since E-8). It adds a decision with its own failure modes (what
counts as test code) and needs its own canaries. Not started; it is worth doing only if S1d time becomes the
bottleneck on larger crates.
