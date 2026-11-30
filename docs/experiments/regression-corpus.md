# Experiment E-10: a generated regression corpus with an independent oracle

Pre-registered 2026-11-30 before any run (this file's commit time is the registration time). Replaces the 9-variant
sample of E-1 as the basis for the detection claim in STATUS.md ("95 % lower bound for 9/9 is only about 70 %").

## Question

Of the behaviour-changing regressions a contributor could introduce into humantime, what share does the template's
stage 3a catch, compared with the minimal CI (`fmt + clippy + test`)? With a sample large enough for a 95 % Wilson
lower bound above 90 % if the template catches everything.

## Why not reuse existing tools (rejected designs)

- **cargo-mutants' mutants as regressions:** on clean humantime the tests kill all of them, so the baseline also
  catches all of them; and S1d uses the same operators (circular).
- **Deleting tests one at a time:** whether S1d then fails *is* the definition of a surviving mutant (circular).

## Design

1. **Generator** (`docs/experiments/evidence/e10/gen.py`, committed before the runs): edits that cargo-mutants does not
   make, applied one per variant to `src/` of humantime `76af473`:
   - integer literal ±1 (`60` → `61`, `3600` → `3599`);
   - swap two adjacent `match` arms with different bodies;
   - replace `checked_*` / `saturating_*` arithmetic with the other family;
   - drop one `?`-guarded early return or one `if` guard (`if c { return Err(..) }` → removed);
   - swap the two operands of a non-commutative binary operator (`a - b` → `b - a`).

   Candidates are enumerated in file order; a fixed seed (`20261130`) draws the sample.
2. **Oracle** (independent of the crate's tests and of the template): a differential harness that calls
   `parse_duration`, `format_duration`, `parse_rfc3339*`, `format_rfc3339*` of the original and the variant on the
   same inputs: all boundary values the generator touched, plus 100 000 inputs from a seeded generator. A variant
   whose outputs never differ is **equivalent** and is dropped, not counted.
3. **Sample:** draw until 60 non-equivalent variants (or the candidates run out; then all of them).
4. **Runs:** for each variant, the baseline (`cargo fmt --check && cargo clippy --all-targets -D warnings &&
   cargo test --all-targets`) and the template (`scripts/pilot.sh pilots/<variant> 3a`), fresh `target/`, the
   clean-user setup of the Quick Start.

## Counting

- **Caught:** non-zero exit, and the first failing gate's log names the changed file (or a test that exercises it).
- **False block:** a non-zero exit for another reason. Control: the unmodified crate, 3 runs, must PASS.
- **Reported:** caught/total for baseline and template with 95 % Wilson intervals; the variants only the template
  catches, with the gate; the variants both miss (these are the findings).
- S1d verdicts that depend on the unseeded random tests (#82) are reported per variant (two runs where S1d decides).

## Registered expectations

- The baseline catches most variants (the crate has 52 tests, 304 of 304 mutants caught).
- The template catches at least every variant the baseline catches (it runs the same tests), plus some through
  S1d (a changed line without a boundary test, as with E-1 R9) and S1e (a new panic path).
- Not predicted: the number both miss.

Decision rule fixed now: the detection claim in STATUS.md and the README is replaced by this experiment's numbers
whatever they are, including if the template catches no more than the baseline.
