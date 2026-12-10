#!/usr/bin/env python3
"""Generate src/core/unicode/text_tables.sig from the Unicode Character Database.

Inputs (Unicode 16.0.0, https://www.unicode.org/Public/16.0.0/ucd/):
UnicodeData.txt, SpecialCasing.txt, PropList.txt, DerivedCoreProperties.txt,
DerivedNormalizationProps.txt, auxiliary/GraphemeBreakProperty.txt and
emoji/emoji-data.txt, all in one directory.

The output holds, for src/core/unicode/unicode.sig:
- properties: runs of code points sharing General_Category,
  Grapheme_Cluster_Break, Extended_Pictographic and Indic_Conjunct_Break;
- white_space: the White_Space code points;
- nfc_quick_check: the ranges whose NFC_Quick_Check is No or Maybe;
- lower / upper / title: full case mappings (UnicodeData's simple mappings,
  replaced by SpecialCasing's unconditional ones), with their scalars in
  case_mapping.

usage: gen_unicode_text.py <ucd-dir> <output.sig>
"""
import sys
from pathlib import Path

GENERAL = ['Lu', 'Ll', 'Lt', 'Lm', 'Lo', 'Mn', 'Mc', 'Me', 'Nd', 'Nl', 'No',
           'Pc', 'Pd', 'Ps', 'Pe', 'Pi', 'Pf', 'Po', 'Sm', 'Sc', 'Sk', 'So',
           'Zs', 'Zl', 'Zp', 'Cc', 'Cf', 'Cs', 'Co', 'Cn']
GRAPHEME = ['Other', 'CR', 'LF', 'Control', 'Extend', 'ZWJ', 'Regional_Indicator',
            'Prepend', 'SpacingMark', 'L', 'V', 'T', 'LV', 'LVT']
CONJUNCT = ['None', 'Linker', 'Consonant', 'Extend']
LIMIT = 0x110000


def fields(path):
    """(first, last, [fields...]) of each data line."""
    for line in path.read_text(encoding='utf8').splitlines():
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(';')]
        codes = parts[0]
        if '..' in codes:
            first, last = codes.split('..')
        else:
            first = last = codes
        yield int(first, 16), int(last, 16), parts[1:]


def rows(values, per_line, width):
    lines = []
    for index in range(0, len(values), per_line):
        chunk = values[index:index + per_line]
        lines.append('    ' + ', '.join(f'0x{v:0{width}X}' for v in chunk) + ',\n')
    return lines


def main():
    ucd = Path(sys.argv[1])
    output = Path(sys.argv[2])

    general = bytearray([GENERAL.index('Cn')]) * LIMIT
    simple = {'lower': {}, 'upper': {}, 'title': {}}
    range_start = None
    for line in (ucd / 'UnicodeData.txt').read_text(encoding='utf8').splitlines():
        f = line.split(';')
        code = int(f[0], 16)
        category = GENERAL.index(f[2])
        if f[1].endswith(', First>'):
            range_start = code
            continue
        if f[1].endswith(', Last>'):
            for c in range(range_start, code + 1):
                general[c] = category
            continue
        general[code] = category
        if f[12]:
            simple['upper'][code] = [int(f[12], 16)]
        if f[13]:
            simple['lower'][code] = [int(f[13], 16)]
        if f[14]:
            simple['title'][code] = [int(f[14], 16)]
        elif f[12]:
            # an empty titlecase mapping is the uppercase one
            simple['title'][code] = [int(f[12], 16)]
    # SpecialCasing: code; lower; title; upper; (condition;)
    for first, _, parts in fields(ucd / 'SpecialCasing.txt'):
        if len(parts) > 3 and parts[3]:
            continue  # conditional (language or context): not applied
        lower, title, upper = ([int(x, 16) for x in p.split()] for p in parts[:3])
        for name, value in (('lower', lower), ('title', title), ('upper', upper)):
            if value == [first]:
                simple[name].pop(first, None)
            else:
                simple[name][first] = value

    grapheme = bytearray(LIMIT)
    for first, last, parts in fields(ucd / 'GraphemeBreakProperty.txt'):
        value = GRAPHEME.index(parts[0])
        for c in range(first, last + 1):
            grapheme[c] = value
    pictographic = bytearray(LIMIT)
    for first, last, parts in fields(ucd / 'emoji-data.txt'):
        if parts[0] == 'Extended_Pictographic':
            for c in range(first, last + 1):
                pictographic[c] = 1
    conjunct = bytearray(LIMIT)
    for first, last, parts in fields(ucd / 'DerivedCoreProperties.txt'):
        if parts[0] == 'InCB':
            value = CONJUNCT.index(parts[1])
            for c in range(first, last + 1):
                conjunct[c] = value
    white = []
    for first, last, parts in fields(ucd / 'PropList.txt'):
        if parts[0] == 'White_Space':
            white.extend(range(first, last + 1))
    quick = []
    for first, last, parts in fields(ucd / 'DerivedNormalizationProps.txt'):
        if parts[0] == 'NFC_QC':
            quick.append((first, last, 1 if parts[1] == 'N' else 2))
    quick.sort()

    # properties: first << 32 | incb << 10 | pict << 9 | gcb << 5 | gc
    runs = []
    previous = None
    for c in range(LIMIT):
        value = conjunct[c] << 10 | pictographic[c] << 9 | grapheme[c] << 5 | general[c]
        if value != previous:
            runs.append(c << 32 | value)
            previous = value

    pool = []
    tables = {}
    longest = 0
    for name in ('lower', 'upper', 'title'):
        entries = []
        for code in sorted(simple[name]):
            value = simple[name][code]
            if value == [code]:
                continue
            longest = max(longest, len(value))
            entries.append(code << 32 | len(pool) << 8 | len(value))
            pool.extend(value)
        tables[name] = entries
    assert len(pool) < 1 << 24

    out = ['//! Generated by tools/gen_unicode_text.py from the Unicode 16.0.0 UCD\n',
           '//! (UnicodeData.txt, SpecialCasing.txt, PropList.txt,\n',
           '//! DerivedCoreProperties.txt, DerivedNormalizationProps.txt,\n',
           '//! GraphemeBreakProperty.txt, emoji-data.txt). Do not edit.\n',
           '//! Packed entries, sorted by their leading field:\n',
           '//! properties: first << 32 | incb << 10 | extended_pictographic << 9 |\n',
           '//!   grapheme_break << 5 | general_category, holding until the next entry;\n',
           '//! nfc_quick_check: first << 29 | last << 8 | (1 No, 2 Maybe);\n',
           '//! lower / upper / title: code << 32 | start << 8 | len (into case_mapping).\n',
           'pub const version = "16.0.0";\n\n',
           f'pub const longest_case_mapping = {longest};\n\n',
           'pub const properties = [_]u64{\n']
    out += rows(runs, 6, 13)
    out.append('};\n\npub const white_space = [_]u21{\n')
    out += rows(white, 8, 4)
    out.append('};\n\npub const nfc_quick_check = [_]u64{\n')
    out += rows([f << 29 | l << 8 | v for f, l, v in quick], 6, 13)
    for name in ('lower', 'upper', 'title'):
        out.append(f'}};\n\npub const {name} = [_]u64{{\n')
        out += rows(tables[name], 6, 13)
    out.append('};\n\npub const case_mapping = [_]u21{\n')
    out += rows(pool, 8, 5)
    out.append('};\n')
    output.write_text(''.join(out), encoding='utf8', newline='\n')
    print(f'{len(runs)} property runs, {len(quick)} quick-check ranges, '
          f'{sum(len(t) for t in tables.values())} case mappings ({len(pool)} scalars)')


if __name__ == '__main__':
    main()
