"""Generates src/core/sql/unicode_full_case.sig from Unicode 16 UCD files
(UnicodeData.txt, SpecialCasing.txt, CaseFolding.txt,
DerivedCoreProperties.txt), used as data only.

Usage: python -I tools/gen_unicode_full_case.py <ucd-16.0.0-dir> src/core/sql/unicode_full_case.sig
"""
import sys, os

ucd, out_path = sys.argv[1], sys.argv[2]

def lines(name):
    with open(os.path.join(ucd, name), encoding='utf-8') as f:
        for line in f:
            line = line.split('#', 1)[0].strip()
            if line:
                yield [p.strip() for p in line.split(';')]

upper, lower, title, gc = {}, {}, {}, {}
first = None
for p in lines('UnicodeData.txt'):
    cp = int(p[0], 16)
    name = p[1]
    if name.endswith(', First>'):
        first = cp
        continue
    rng = [cp]
    if name.endswith(', Last>'):
        rng = range(first, cp + 1)
    for c in rng:
        gc[c] = p[2]
    if p[12]: upper[cp] = int(p[12], 16)
    if p[13]: lower[cp] = int(p[13], 16)
    if p[14]: title[cp] = int(p[14], 16)
    elif p[12]: title[cp] = int(p[12], 16)

fold, full_fold = {}, {}
for p in lines('CaseFolding.txt'):
    cp = int(p[0], 16)
    status = p[1]
    mapping = [int(x, 16) for x in p[2].split()]
    if status in ('C', 'S'):
        fold[cp] = mapping[0]
    elif status == 'F':
        full_fold[cp] = mapping

special = {}
for p in lines('SpecialCasing.txt'):
    cp = int(p[0], 16)
    cond = p[4] if len(p) > 4 else ''
    final_sigma = False
    if cond:
        words = cond.split()
        if words != ['Final_Sigma']:
            continue  # language-sensitive or other contexts: not applied
        final_sigma = True
    def seq(s):
        return [int(x, 16) for x in s.split()]
    special[cp] = {'lower': seq(p[1]), 'title': seq(p[2]), 'upper': seq(p[3]), 'fold': None, 'sigma': final_sigma}

def simple(table, cp):
    return table.get(cp, cp)

for cp, mapping in full_fold.items():
    if cp not in special:
        special[cp] = {'lower': [simple(lower, cp)], 'title': [simple(title, cp)], 'upper': [simple(upper, cp)], 'fold': None, 'sigma': False}
    special[cp]['fold'] = mapping
for cp, entry in special.items():
    if entry['fold'] is None:
        entry['fold'] = [simple(fold, cp)]

props = {'Alphabetic': [], 'Cased': [], 'Case_Ignorable': []}
for p in lines('DerivedCoreProperties.txt'):
    if p[1] in props:
        r = p[0].split('..')
        a = int(r[0], 16)
        b = int(r[-1], 16)
        props[p[1]].append((a, b))

def merge(ranges):
    ranges.sort()
    outr = []
    for a, b in ranges:
        if outr and a <= outr[-1][1] + 1:
            outr[-1] = (outr[-1][0], max(outr[-1][1], b))
        else:
            outr.append((a, b))
    return outr

digits = merge([(c, c) for c, g in gc.items() if g == 'Nd'])
punctuation = merge([(c, c) for c, g in gc.items() if g.startswith('P')])

def runs(table):
    items = sorted((c, m) for c, m in table.items() if c != m)
    keys = set(c for c, _ in items)
    result = []
    for c, m in items:
        d = m - c
        if result:
            s, e, rd, st = result[-1]
            if rd == d:
                if st in (0, 1) and c == e + 1:
                    result[-1] = (s, c, d, 1)
                    continue
                if st in (0, 2) and c == e + 2 and (e + 1) not in keys:
                    result[-1] = (s, c, d, 2)
                    continue
        result.append((c, c, d, 0))
    return [(s, e, d, st or 1) for s, e, d, st in result]

def emit_runs(name, rs, f):
    f.write('pub const %s = [_]Run{\n' % name)
    for s, e, d, st in rs:
        f.write('    .{ .start = 0x%x, .end = 0x%x, .delta = %d, .stride = %d },\n' % (s, e, d, st))
    f.write('};\n\n')

def emit_ranges(name, rs, f):
    f.write('pub const %s = [_][2]u32{\n' % name)
    for i in range(0, len(rs), 6):
        f.write('    ' + ' '.join('.{ 0x%x, 0x%x },' % r for r in rs[i:i + 6]) + '\n')
    f.write('};\n\n')

def seqlit(s):
    pad = s + [0] * (3 - len(s))
    return '.{ .len = %d, .cps = .{ 0x%x, 0x%x, 0x%x } }' % (len(s), pad[0], pad[1], pad[2])

with open(out_path, 'w', encoding='utf-8', newline='\n') as f:
    f.write('''//! Unicode 16.0 case mapping and properties of the builtin collation
//! provider (PostgreSQL 18 src/common/unicode_case.c, unicode_category.c):
//! simple lower / title / upper / fold mappings, the full (special)
//! mappings of SpecialCasing.txt without its language-sensitive entries
//! plus CaseFolding.txt's F foldings, and the Alphabetic, Cased,
//! Case_Ignorable, Nd and P (punctuation) sets. Generated from the Unicode Character
//! Database (UnicodeData.txt, SpecialCasing.txt, CaseFolding.txt,
//! DerivedCoreProperties.txt) used as data; do not edit by hand.

pub const Run = struct { start: u32, end: u32, delta: i32, stride: u8 };

/// Code points start, start + stride, ... end map to code point + delta;
/// runs are disjoint and sorted.
pub fn mapped(runs: []const Run, cp: u32) u32 {
    var low: usize = 0;
    var high: usize = runs.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (runs[mid].end < cp) low = mid + 1 else if (runs[mid].start > cp) high = mid else {
            const run = runs[mid];
            if ((cp - run.start) % run.stride != 0) return cp;
            return @intCast(@as(i64, cp) + run.delta);
        }
    }
    return cp;
}

pub fn inRanges(ranges: []const [2]u32, cp: u32) bool {
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (ranges[mid][1] < cp) low = mid + 1 else if (ranges[mid][0] > cp) high = mid else return true;
    }
    return false;
}

/// A full mapping: up to three code points.
pub const Seq = struct { len: u8, cps: [3]u32 };

/// A code point with a full mapping; `final_sigma` entries apply only
/// where the Final_Sigma condition holds.
pub const Special = struct { cp: u32, final_sigma: bool, lower: Seq, title: Seq, upper: Seq, fold: Seq };

pub fn special(cp: u32) ?*const Special {
    var low: usize = 0;
    var high: usize = specials.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (specials[mid].cp < cp) low = mid + 1 else if (specials[mid].cp > cp) high = mid else return &specials[mid];
    }
    return null;
}

''')
    emit_runs('lower_runs', runs(lower), f)
    emit_runs('upper_runs', runs(upper), f)
    emit_runs('title_runs', runs(title), f)
    emit_runs('fold_runs', runs(fold), f)
    f.write('pub const specials = [_]Special{\n')
    for cp in sorted(special):
        e = special[cp]
        f.write('    .{ .cp = 0x%x, .final_sigma = %s, .lower = %s, .title = %s, .upper = %s, .fold = %s },\n' % (
            cp, 'true' if e['sigma'] else 'false', seqlit(e['lower']), seqlit(e['title']), seqlit(e['upper']), seqlit(e['fold'])))
    f.write('};\n\n')
    emit_ranges('alphabetic', merge(props['Alphabetic']), f)
    emit_ranges('cased', merge(props['Cased']), f)
    emit_ranges('case_ignorable', merge(props['Case_Ignorable']), f)
    emit_ranges('decimal_digit', digits, f)
    emit_ranges('punctuation', punctuation, f)
print('specials', len(special), 'lower', len(runs(lower)), 'upper', len(runs(upper)), 'title', len(runs(title)), 'fold', len(runs(fold)))
