#!/usr/bin/env python3
"""E-10 sampling: draw candidates with the registered seed, keep those the differential oracle shows to change
behaviour, until 60 are kept or the candidates run out.

usage: sample.py <e10 dir with orig/ oracle/ cand.tsv> [target=60]
Writes <dir>/oracle.tsv (every candidate tried: COMPILE-FAIL, EQUIVALENT or DIFF with the first differing input)
and <dir>/variants/<id>.patch for the kept ones (a unified diff against orig/).
"""
import ast, random, shutil, subprocess, sys, pathlib

SEED = 20261130


def apply(root, row):
    f = root / row['file']
    lines = f.read_text().split('\n')
    i = int(row['line']) - 1
    old = ast.literal_eval(row['old']).split('\n')
    new = ast.literal_eval(row['new'])
    new = new.split('\n') if new else []
    assert lines[i:i + len(old)] == old, (row['id'], 'source does not match the candidate')
    lines[i:i + len(old)] = new
    f.write_text('\n'.join(lines))


def main():
    d = pathlib.Path(sys.argv[1]).resolve()
    target = int(sys.argv[2]) if len(sys.argv) > 2 else 60
    hdr, *rows = (d / 'cand.tsv').read_text().rstrip('\n').split('\n')
    keys = hdr.split('\t')
    rows = [dict(zip(keys, r.split('\t'))) for r in rows]
    random.Random(SEED).shuffle(rows)
    (d / 'variants').mkdir(exist_ok=True)
    out = [hdr + '\tverdict\tdetail']
    kept = 0
    for row in rows:
        if kept >= target:
            break
        var = d / 'var'
        if var.exists():
            shutil.rmtree(var)
        shutil.copytree(d / 'orig', var, ignore=shutil.ignore_patterns('.git', 'target'))
        apply(var, row)
        toml = var / 'Cargo.toml'
        toml.write_text(toml.read_text().replace('name = "humantime"', 'name = "humantime_var"', 1))
        b = subprocess.run(['cargo', 'build', '--release', '--offline', '-q'], cwd=d / 'oracle',
                           capture_output=True, text=True)
        if b.returncode != 0:
            verdict, detail = 'COMPILE-FAIL', b.stderr.strip().split('\n')[0][:200]
        else:
            r = subprocess.run(['cargo', 'run', '--release', '--offline', '-q'], cwd=d / 'oracle',
                               capture_output=True, text=True, timeout=600)
            line = (r.stdout.strip().split('\n') or [''])[-1][:300]
            verdict, detail = ('DIFF', line) if r.returncode == 1 and line.startswith('DIFF') else \
                ('EQUIVALENT', line) if r.returncode == 0 else ('ORACLE-ERROR', (r.stderr or line)[:200])
        if verdict == 'DIFF':
            kept += 1
            p = subprocess.run(['diff', '-u', f"orig/{row['file']}", f"var/{row['file']}"], cwd=d,
                               capture_output=True, text=True).stdout
            p = p.replace(f"--- orig/{row['file']}", f"--- a/{row['file']}").replace(
                f"+++ var/{row['file']}", f"+++ b/{row['file']}")
            (d / 'variants' / f"{row['id']}.patch").write_text(p)
        out.append('\t'.join(row[k] for k in keys) + f'\t{verdict}\t{detail.replace(chr(9), " ")}')
        print(row['id'], row['op'], verdict, detail[:120], flush=True)
    (d / 'oracle.tsv').write_text('\n'.join(out) + '\n')
    print(f'kept {kept} of {len(out) - 1} tried')


if __name__ == '__main__':
    main()
