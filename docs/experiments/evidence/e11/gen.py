#!/usr/bin/env python3
"""E-11 generator: enumerate one-edit regressions of humantime src/ that cargo-mutants does not make.

usage: gen.py <crate dir> <out.tsv>
Writes one row per candidate: id, file, line, op, old line, new line (lines as Python repr; a removal spans
several lines and stores them joined with \\n). Test modules (from `#[cfg(test)]` to the end of the file) are skipped.
"""
import re, sys, pathlib

MASK = re.compile(r'//.*$|"(?:\\.|[^"\\])*"|b?\'(?:\\.|[^\'\\])\'')
INT = re.compile(r'(?<![\w.])(\d[\d_]*)(?=(?:u8|u16|u32|u64|u128|usize|i32|i64)?\b)(?!\.\d)')
FAMILY = {'checked_': 'saturating_', 'saturating_': 'wrapping_', 'wrapping_': 'saturating_'}
FAM = re.compile(r'\.(checked_|saturating_|wrapping_)(add|sub|mul)\(')
SUB = re.compile(r'(?<![\w.])([A-Za-z_][\w.]*|\d+) - ([A-Za-z_][\w.]*|\d+)(?![\w(])')
ARM = re.compile(r'^(\s*)(.+?) => (.+?),\s*$')


def masked(line):
    return MASK.sub(lambda m: ' ' * len(m.group(0)), line)


def candidates(root):
    for path in sorted((root / 'src').glob('*.rs')):
        rel = str(path.relative_to(root))
        lines = path.read_text().split('\n')
        end = next((i for i, l in enumerate(lines) if l.strip() == '#[cfg(test)]'), len(lines))
        for i in range(end):
            line = lines[i]
            s = line.strip()
            if not s or s.startswith(('//', '#', 'use ')):
                continue
            m_line = masked(line)
            for m in INT.finditer(m_line):
                v = int(m.group(1).replace('_', ''))
                for nv in (v + 1, v - 1):
                    if nv < 0:
                        continue
                    new = line[:m.start(1)] + str(nv) + line[m.end(1):]
                    yield rel, i, 'int%+d' % (nv - v), [line], [new]
            for m in FAM.finditer(m_line):
                new = line[:m.start(1)] + FAMILY[m.group(1)] + line[m.end(1):]
                yield rel, i, 'arith-family', [line], [new]
            for m in SUB.finditer(m_line):
                new = line[:m.start()] + m.group(2) + ' - ' + m.group(1) + line[m.end():]
                yield rel, i, 'swap-sub', [line], [new]
            # an `if <cond> {` / `return Err(..);` / `}` guard, removed whole
            if (s.startswith('if ') and s.endswith('{') and i + 2 < end
                    and lines[i + 1].strip().startswith('return Err(') and lines[i + 2].strip() == '}'):
                yield rel, i, 'drop-guard', lines[i:i + 3], []
            # two adjacent single-line match arms with different bodies: swap the bodies
            a, b = ARM.match(line), ARM.match(lines[i + 1]) if i + 1 < end else None
            if a and b and a.group(1) == b.group(1) and a.group(3) != b.group(3) and '{' not in a.group(3) + b.group(3):
                yield rel, i, 'swap-arms', lines[i:i + 2], [
                    f'{a.group(1)}{a.group(2)} => {b.group(3)},', f'{b.group(1)}{b.group(2)} => {a.group(3)},']


def main():
    root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
    rows = ['id\tfile\tline\top\told\tnew']
    for n, (rel, i, op, old, new) in enumerate(candidates(root), 1):
        rows.append('\t'.join([f'G{n:03d}', rel, str(i + 1), op, repr('\n'.join(old)), repr('\n'.join(new))]))
    out.write_text('\n'.join(rows) + '\n')
    print(f'{len(rows) - 1} candidates -> {out}')


if __name__ == '__main__':
    main()
