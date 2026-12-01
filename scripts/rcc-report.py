#!/usr/bin/env python3
"""Machine-readable reports from a rust-cicd-core evidence directory.

  rcc-report.py <evidence-dir>      writes <dir>/report.json (every gate) and <dir>/report.sarif (SARIF 2.1.0,
                                    one result per gate that did not PASS; GitHub code scanning reads it)
  rcc-report.py --self-test         checks the converter on synthetic evidence; exit 0 only if every case holds

results.tsv (id, step, expect, exit, reason_check, verdict) is the source. A failing gate's location is the first
`<path>.rs:<line>[:<col>]` in its log (e.g. a MISSED mutant); without one, Cargo.toml line 1. Exit 0 when written,
2 on unreadable or malformed evidence (nothing is written then).
"""
import json
import os
import re
import sys
import tempfile

HEADER = ["id", "step", "expect", "exit", "reason_check", "verdict"]
LOC = re.compile(r"(?<![\w/.-])((?:src|tests|benches|examples|fuzz)/[\w./-]+\.rs):(\d+)(?::(\d+))?")
SARIF_SCHEMA = "https://json.schemastore.org/sarif-2.1.0.json"


def read_results(d):
    rows = []
    with open(os.path.join(d, "results.tsv"), encoding="utf-8") as f:
        lines = f.read().splitlines()
    if not lines or lines[0].split("\t") != HEADER:
        raise ValueError("results.tsv header is not " + "\t".join(HEADER))
    for n, line in enumerate(lines[1:], 2):
        if not line:
            continue
        cols = line.split("\t")
        if len(cols) != len(HEADER) or not cols[0]:
            raise ValueError(f"results.tsv line {n}: expected {len(HEADER)} columns")
        rows.append(dict(zip(HEADER, cols)))
    if not rows:
        raise ValueError("results.tsv has no gate rows")
    return rows


def gate_log(d, row):
    p = os.path.join(d, f"{row['id']}-{row['step']}.log")
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            return f.read().splitlines()
    except OSError:
        return []


def reason(log):
    for line in log:
        if line and not line.startswith("$ "):
            return line.strip()[:500]
    return "no output"


def location(log):
    for line in log:
        m = LOC.search(line)
        if m:
            region = {"startLine": int(m.group(2))}
            if m.group(3):
                region["startColumn"] = int(m.group(3))
            return {"artifactLocation": {"uri": m.group(1)}, "region": region}
    return {"artifactLocation": {"uri": "Cargo.toml"}, "region": {"startLine": 1}}


def build(d):
    rows = read_results(d)
    gates, results, rules = [], [], {}
    for r in rows:
        log = gate_log(d, r)
        ok = r["verdict"] == "PASS"
        gates.append({"id": r["id"], "step": r["step"], "verdict": r["verdict"], "exit": r["exit"],
                      "expect": r["expect"], "reason": None if ok else reason(log)})
        if ok:
            continue
        rid = f"{r['id']}-{r['step']}"
        rules.setdefault(rid, {"id": rid, "name": r["step"],
                               "shortDescription": {"text": f"rust-cicd-core gate {r['id']} ({r['step']})"},
                               "helpUri": "https://github.com/Demiurg-AU/rust-cicd-core/blob/main/docs/QUICKSTART.md"})
        results.append({"ruleId": rid, "level": "error",
                        "message": {"text": f"{r['id']} {r['step']}: {r['verdict']} - {reason(log)}"},
                        "locations": [{"physicalLocation": location(log)}]})
    passed = sum(1 for g in gates if g["verdict"] == "PASS")
    report = {"format": "rust-cicd-core-report/1", "total": len(gates), "passed": passed,
              "failed": len(gates) - passed, "verdict": "PASS" if passed == len(gates) else "FAIL", "gates": gates}
    sarif = {"$schema": SARIF_SCHEMA, "version": "2.1.0",
             "runs": [{"tool": {"driver": {"name": "rust-cicd-core",
                                           "informationUri": "https://github.com/Demiurg-AU/rust-cicd-core",
                                           "rules": list(rules.values())}},
                       "results": results}]}
    return report, sarif


def write(d):
    report, sarif = build(d)
    for name, obj in (("report.json", report), ("report.sarif", sarif)):
        with open(os.path.join(d, name), "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=1, sort_keys=True)
            f.write("\n")
    print(f"REPORT {report['passed']}/{report['total']} PASS; {len(sarif['runs'][0]['results'])} SARIF results")


def self_test():
    ok = True

    def case(name, cond):
        nonlocal ok
        print(("ok   " if cond else "FAIL ") + name)
        ok &= bool(cond)

    with tempfile.TemporaryDirectory() as d:
        hdr = "\t".join(HEADER) + "\n"
        with open(os.path.join(d, "results.tsv"), "w") as f:
            f.write(hdr + "S1a\tfmt\tpass\t0\tn/a\tPASS\nS1d\tmutation\tpass\t1\tn/a\tFAIL\n")
        with open(os.path.join(d, "S1d-mutation.log"), "w") as f:
            f.write("$ mutants_gate x\nMISSED   src/date.rs:43:9: replace fmt -> Ok(Default::default())\n")
        report, sarif = build(d)
        res = sarif["runs"][0]["results"]
        case("failing gate becomes one SARIF result", len(res) == 1 and res[0]["ruleId"] == "S1d-mutation")
        loc = res[0]["locations"][0]["physicalLocation"] if res else {}
        case("location from the log", loc.get("artifactLocation", {}).get("uri") == "src/date.rs"
             and loc.get("region") == {"startLine": 43, "startColumn": 9})
        case("message names the reason", res and "MISSED   src/date.rs:43:9" in res[0]["message"]["text"])
        case("json counts and verdict", report["total"] == 2 and report["failed"] == 1 and report["verdict"] == "FAIL")
        with open(os.path.join(d, "results.tsv"), "w") as f:
            f.write(hdr + "S1a\tfmt\tpass\t0\tn/a\tPASS\n")
        report, sarif = build(d)
        case("all PASS: no SARIF results, verdict PASS", not sarif["runs"][0]["results"] and report["verdict"] == "PASS")
        with open(os.path.join(d, "results.tsv"), "w") as f:
            f.write(hdr + "C1\tx\tfail\t1\tmatched\tFAIL_WRONG_REASON\n")
        _, sarif = build(d)
        loc = sarif["runs"][0]["results"][0]["locations"][0]["physicalLocation"]
        case("no log location: Cargo.toml line 1", loc["artifactLocation"]["uri"] == "Cargo.toml")
        for bad in ("id\tstep\n", hdr, hdr + "S1a\tfmt\tpass\n"):
            with open(os.path.join(d, "results.tsv"), "w") as f:
                f.write(bad)
            try:
                build(d)
                case(f"malformed results.tsv refused: {bad!r}", False)
            except ValueError:
                case(f"malformed results.tsv refused: {bad[:20]!r}", True)
    print("REPORT self-test " + ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    if len(argv) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    try:
        write(argv[1])
    except (OSError, ValueError) as e:
        print(f"REPORT not written: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
