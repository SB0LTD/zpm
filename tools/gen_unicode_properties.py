#!/usr/bin/env python3
"""Generate src/core/unicode/property_tables.sig from the Unicode Character Database.

Inputs (Unicode 16.0.0), all under one directory laid out as UCD.zip
unpacks (https://www.unicode.org/Public/16.0.0/ucd/UCD.zip), plus
emoji-sequences.txt (https://www.unicode.org/Public/emoji/16.0/) and
IdentifierStatus.txt (https://www.unicode.org/Public/security/16.0.0/)
copied into it.

The output holds, for src/core/unicode/unicode.sig, the properties that
text_tables.sig (tools/gen_unicode_text.py) does not:
- binary: runs of code points sharing the binary properties in BINARY (a
  bit each, in that order: unicode.Binary's tags after the first 24),
  first << 43 | bits, holding until the next entry;
- one struct per enumerated property in ENUMERATED, holding `Value` (an
  enum of the property's values by their long names in
  PropertyValueAliases.txt, in its order), `default` (its @missing value)
  and `runs` (first << 11 | value, holding until the next entry);
- lead_canonical_combining_class / trail_canonical_combining_class: the
  combining classes of the first and last code points of a code point's
  full canonical decomposition, as runs (first << 11 | class).

Derived here (UCD files list them nowhere): Basic_Emoji's single code
points (emoji-sequences.txt), Case_Sensitive (a code point that case
mapping or folding changes, or that one maps to), NFD_Inert, NFKD_Inert,
NFC_Inert, NFKC_Inert and Segment_Starter (UAX #15's stable code points,
section 9: no decomposition, combining class 0, and for the composed
forms neither combining with a following code point nor ending in one
that does; a segment starter has combining class 0, is not NFC_QC=Maybe
and is never a non-first code point of a canonical decomposition).

usage: gen_unicode_properties.py <ucd-dir> <output.sig>
"""
import re
import sys
from pathlib import Path

LIMIT = 0x110000

# Binary properties after text_tables' 24 (unicode.Binary's order), and
# their files ('derived' ones are computed below).
BINARY = [
    ('Join_Control', 'PropList.txt'),
    ('Hyphen', 'PropList.txt'),
    ('Terminal_Punctuation', 'PropList.txt'),
    ('Ideographic', 'PropList.txt'),
    ('Diacritic', 'PropList.txt'),
    ('Extender', 'PropList.txt'),
    ('Noncharacter_Code_Point', 'PropList.txt'),
    ('IDS_Binary_Operator', 'PropList.txt'),
    ('IDS_Trinary_Operator', 'PropList.txt'),
    ('IDS_Unary_Operator', 'PropList.txt'),
    ('Radical', 'PropList.txt'),
    ('Unified_Ideograph', 'PropList.txt'),
    ('Deprecated', 'PropList.txt'),
    ('Soft_Dotted', 'PropList.txt'),
    ('Logical_Order_Exception', 'PropList.txt'),
    ('ID_Compat_Math_Start', 'PropList.txt'),
    ('ID_Compat_Math_Continue', 'PropList.txt'),
    ('Sentence_Terminal', 'PropList.txt'),
    ('Pattern_White_Space', 'PropList.txt'),
    ('Pattern_Syntax', 'PropList.txt'),
    ('Prepended_Concatenation_Mark', 'PropList.txt'),
    ('Regional_Indicator', 'PropList.txt'),
    ('Modifier_Combining_Mark', 'PropList.txt'),
    ('Grapheme_Base', 'DerivedCoreProperties.txt'),
    ('Grapheme_Extend', 'DerivedCoreProperties.txt'),
    ('Grapheme_Link', 'DerivedCoreProperties.txt'),
    ('Changes_When_Lowercased', 'DerivedCoreProperties.txt'),
    ('Changes_When_Uppercased', 'DerivedCoreProperties.txt'),
    ('Changes_When_Titlecased', 'DerivedCoreProperties.txt'),
    ('Changes_When_Casefolded', 'DerivedCoreProperties.txt'),
    ('Changes_When_Casemapped', 'DerivedCoreProperties.txt'),
    ('Full_Composition_Exclusion', 'DerivedNormalizationProps.txt'),
    ('Changes_When_NFKC_Casefolded', 'DerivedNormalizationProps.txt'),
    ('Bidi_Mirrored', 'derived'),
    ('Basic_Emoji', 'derived'),
    ('Case_Sensitive', 'derived'),
    ('NFD_Inert', 'derived'),
    ('NFKD_Inert', 'derived'),
    ('NFC_Inert', 'derived'),
    ('NFKC_Inert', 'derived'),
    ('Segment_Starter', 'derived'),
]
FILE_NAMES = {'Full_Composition_Exclusion': 'Full_Composition_Exclusion',
              'Changes_When_NFKC_Casefolded': 'Changes_When_NFKC_Casefolded'}

# (zpm name, PropertyValueAliases short name, file, value field index)
ENUMERATED = [
    ('bidi_class', 'bc', 'extracted/DerivedBidiClass.txt', 0),
    ('block', 'blk', 'Blocks.txt', 0),
    ('decomposition_type', 'dt', 'extracted/DerivedDecompositionType.txt', 0),
    ('east_asian_width', 'ea', 'EastAsianWidth.txt', 0),
    ('joining_group', 'jg', 'extracted/DerivedJoiningGroup.txt', 0),
    ('joining_type', 'jt', 'extracted/DerivedJoiningType.txt', 0),
    ('line_break', 'lb', 'LineBreak.txt', 0),
    ('script', 'sc', 'Scripts.txt', 0),
    ('hangul_syllable_type', 'hst', 'HangulSyllableType.txt', 0),
    ('nfd_quick_check', 'NFD_QC', 'DerivedNormalizationProps.txt', 'NFD_QC'),
    ('nfkd_quick_check', 'NFKD_QC', 'DerivedNormalizationProps.txt', 'NFKD_QC'),
    ('nfc_quick_check', 'NFC_QC', 'DerivedNormalizationProps.txt', 'NFC_QC'),
    ('nfkc_quick_check', 'NFKC_QC', 'DerivedNormalizationProps.txt', 'NFKC_QC'),
    ('bidi_paired_bracket_type', 'bpt', 'BidiBrackets.txt', 1),
    ('indic_positional_category', 'InPC', 'IndicPositionalCategory.txt', 0),
    ('indic_syllabic_category', 'InSC', 'IndicSyllabicCategory.txt', 0),
    ('vertical_orientation', 'vo', 'VerticalOrientation.txt', 0),
    ('identifier_status', None, 'IdentifierStatus.txt', 0),
]
# UTS #39's Identifier_Status is not in PropertyValueAliases.txt.
IDENTIFIER_STATUS = ['Restricted', 'Allowed']


def lines(path):
    for line in path.read_text(encoding='utf8').splitlines():
        yield line


def parse_range(codes):
    if '..' in codes:
        first, last = codes.split('..')
    else:
        first = last = codes
    return int(first, 16), int(last, 16)


def fields(path):
    """(first, last, [fields...]) of each data line."""
    for line in lines(path):
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(';')]
        first, last = parse_range(parts[0])
        yield first, last, parts[1:]


def missing(path):
    """(first, last, value) of each @missing line, in file order."""
    for line in lines(path):
        m = re.match(r'#\s*@missing:\s*([0-9A-Fa-f.]+)\s*;\s*(.*)$', line)
        if m:
            parts = [p.strip() for p in m.group(2).split(';')]
            first, last = parse_range(m.group(1))
            yield first, last, parts


def loose(name):
    return re.sub(r'[\s_-]', '', name).lower()


def value_aliases(ucd):
    """PVA short property name -> ([long names in order], {loose alias: long})."""
    out = {}
    for line in lines(ucd / 'PropertyValueAliases.txt'):
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(';')]
        prop = parts[0]
        if prop == 'ccc':
            continue
        names, alias = out.setdefault(prop, ([], {}))
        long = parts[2]
        if long not in names:
            names.append(long)
        for a in parts[1:]:
            alias[loose(a)] = long
    return out


def rows(values, per_line, width):
    out = []
    for index in range(0, len(values), per_line):
        chunk = values[index:index + per_line]
        out.append('    ' + ', '.join(f'0x{v:0{width}X}' for v in chunk) + ',\n')
    return out


def runs_of(values, shift):
    out = []
    previous = None
    for c in range(LIMIT):
        if values[c] != previous:
            out.append(c << shift | values[c])
            previous = values[c]
    return out


def main():
    ucd = Path(sys.argv[1])
    output = Path(sys.argv[2])
    pva = value_aliases(ucd)

    # ── UnicodeData: combining classes, decompositions, mirroring, case ──
    ccc = bytearray(LIMIT)
    decomposition = {}   # code -> (compat?, [codes])
    mirrored = bytearray(LIMIT)
    case_pairs = []
    range_start = None
    for line in lines(ucd / 'UnicodeData.txt'):
        f = line.split(';')
        code = int(f[0], 16)
        if f[1].endswith(', First>'):
            range_start = code
            continue
        span = range(range_start, code + 1) if f[1].endswith(', Last>') else [code]
        for c in span:
            ccc[c] = int(f[3])
            if f[9] == 'Y':
                mirrored[c] = 1
        if f[5]:
            d = f[5].split()
            compat = d[0].startswith('<')
            if compat:
                d = d[1:]
            decomposition[code] = (compat, [int(x, 16) for x in d])
        for k in (12, 13, 14):
            if f[k]:
                case_pairs.append((code, [int(f[k], 16)]))
    for first, _, parts in fields(ucd / 'SpecialCasing.txt'):
        if len(parts) > 3 and parts[3]:
            continue
        for p in parts[:3]:
            v = [int(x, 16) for x in p.split()]
            if v != [first]:
                case_pairs.append((first, v))
    for first, _, parts in fields(ucd / 'CaseFolding.txt'):
        if parts[0] in ('C', 'F', 'S'):
            case_pairs.append((first, [int(x, 16) for x in parts[1].split()]))

    S_BASE, L_BASE, V_BASE, T_BASE = 0xAC00, 0x1100, 0x1161, 0x11A7
    L_COUNT, V_COUNT, T_COUNT = 19, 21, 28
    N_COUNT = V_COUNT * T_COUNT
    S_COUNT = L_COUNT * N_COUNT

    def full(code, compat):
        if S_BASE <= code < S_BASE + S_COUNT:
            s = code - S_BASE
            out = [L_BASE + s // N_COUNT, V_BASE + (s % N_COUNT) // T_COUNT]
            if s % T_COUNT:
                out.append(T_BASE + s % T_COUNT)
            return out
        d = decomposition.get(code)
        if d is None or (d[0] and not compat):
            return [code]
        out = []
        for x in d[1]:
            out.extend(full(x, compat))
        return out

    # ── binary properties ──
    names = [n for n, _ in BINARY]
    binary = [0] * LIMIT
    found = set()
    for file in sorted({f for _, f in BINARY if f != 'derived'}):
        for first, last, parts in fields(ucd / file):
            if parts[0] in names:
                found.add(parts[0])
                bit = 1 << names.index(parts[0])
                for c in range(first, last + 1):
                    binary[c] |= bit
    for n, f in BINARY:
        if f != 'derived' and n not in found:
            sys.exit(f'{n} is not in {f}')

    def set_bit(name, c):
        binary[c] |= 1 << names.index(name)

    for c in range(LIMIT):
        if mirrored[c]:
            set_bit('Bidi_Mirrored', c)
    for line in lines(ucd / 'emoji-sequences.txt'):
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(';')]
        if parts[1] == 'Basic_Emoji' and ' ' not in parts[0]:
            first, last = parse_range(parts[0])
            for c in range(first, last + 1):
                set_bit('Basic_Emoji', c)
    for code, value in case_pairs:
        if value != [code]:
            set_bit('Case_Sensitive', code)
            for v in value:
                set_bit('Case_Sensitive', v)

    quick = {}
    for q in ('NFD_QC', 'NFKD_QC', 'NFC_QC', 'NFKC_QC'):
        quick[q] = bytearray(b'Y' * LIMIT)
    for first, last, parts in fields(ucd / 'DerivedNormalizationProps.txt'):
        if parts[0] in quick:
            for c in range(first, last + 1):
                quick[parts[0]][c] = ord(parts[1])
    exclusion = set()
    for first, last, parts in fields(ucd / 'DerivedNormalizationProps.txt'):
        if parts[0] == 'Full_Composition_Exclusion':
            exclusion.update(range(first, last + 1))
    forward = set(range(L_BASE, L_BASE + L_COUNT))
    forward.update(S_BASE + i for i in range(0, S_COUNT, T_COUNT))  # LV
    non_first = set()
    for code, (compat, d) in decomposition.items():
        if compat:
            continue
        if len(d) == 2 and code not in exclusion:
            forward.add(d[0])
        for x in full(code, False)[1:]:
            non_first.add(x)
    for c in range(LIMIT):
        if ccc[c] != 0:
            continue
        if quick['NFD_QC'][c] == ord('Y'):
            set_bit('NFD_Inert', c)
        if quick['NFKD_QC'][c] == ord('Y'):
            set_bit('NFKD_Inert', c)
        for q, name, compat in (('NFC_QC', 'NFC_Inert', False), ('NFKC_QC', 'NFKC_Inert', True)):
            if quick[q][c] != ord('Y') or c in forward:
                continue
            last = full(c, compat)[-1]
            if ccc[last] == 0 and last not in forward:
                set_bit(name, c)
        if quick['NFC_QC'][c] != ord('M') and c not in non_first:
            set_bit('Segment_Starter', c)
    assert len(names) <= 43
    binary_runs = runs_of(binary, 43)

    # ── enumerated properties ──
    enumerated = []
    for zname, short, file, field in ENUMERATED:
        if short is None:
            values, alias = IDENTIFIER_STATUS, {loose(v): v for v in IDENTIFIER_STATUS}
        else:
            values, alias = pva[short]
        path = ucd / file
        table = [None] * LIMIT
        default = None
        for first, last, parts in missing(path):
            if isinstance(field, str):
                if parts[0] != field:
                    continue
                v = parts[1]
            else:
                v = parts[field] if field < len(parts) else parts[0]
            long = alias[loose(v)]
            if first == 0 and last == 0x10FFFF:
                default = long
            for c in range(first, last + 1):
                table[c] = long
        if default is None:
            default = {'bpt': 'None', 'NFD_QC': 'Yes', 'NFKD_QC': 'Yes', 'NFC_QC': 'Yes',
                       'NFKC_QC': 'Yes', None: 'Restricted'}[short]
        for first, last, parts in fields(path):
            if isinstance(field, str):
                if parts[0] != field:
                    continue
                v = parts[1]
            else:
                v = parts[field]
            long = alias[loose(v)]
            for c in range(first, last + 1):
                table[c] = long
        index = {v: i for i, v in enumerate(values)}
        coded = [index[t if t is not None else default] for t in table]
        assert len(values) < 2048
        enumerated.append((zname, short, file, values, default, runs_of(coded, 11)))

    lead = [0] * LIMIT
    trail = [0] * LIMIT
    for code in decomposition:
        if not decomposition[code][0]:
            d = full(code, False)
            lead[code] = ccc[d[0]]
            trail[code] = ccc[d[-1]]
    for c in range(LIMIT):
        if c not in decomposition:
            lead[c] = trail[c] = ccc[c]

    out = ['//! Generated by tools/gen_unicode_properties.py from the Unicode 16.0.0 UCD\n',
           '//! (PropList.txt, DerivedCoreProperties.txt, DerivedNormalizationProps.txt,\n',
           '//! UnicodeData.txt, SpecialCasing.txt, CaseFolding.txt, PropertyValueAliases.txt,\n',
           '//! the enumerated properties\' files named below, emoji-sequences.txt and\n',
           '//! UTS #39\'s IdentifierStatus.txt). Do not edit.\n',
           '//! binary: first << 43 | a bit per property (binary_names, unicode.Binary\'s\n',
           '//!   tags after its first 24), holding until the next entry;\n',
           '//! each enumerated property: runs of first << 11 | @intFromEnum(Value),\n',
           '//!   holding until the next entry;\n',
           '//! lead/trail_canonical_combining_class: runs of first << 11 | class.\n',
           'pub const version = "16.0.0";\n\n',
           'pub const binary_names = [_][]const u8{\n']
    for n in names:
        out.append(f'    "{n.lower()}",\n')
    out.append('};\n\npub const binary = [_]u64{\n')
    out += rows(binary_runs, 6, 16)
    out.append('};\n')
    for zname, short, file, values, default, runs in enumerated:
        out.append(f'\n/// {short or "Identifier_Status"} ({file})\n')
        out.append(f'pub const {zname} = struct {{\n')
        out.append(f'    pub const Value = enum(u11) {{\n')
        for i in range(0, len(values), 6):
            out.append('        ' + ', '.join(f'@"{v}"' for v in values[i:i + 6]) + ',\n')
        out.append('    };\n')
        out.append(f'    pub const default: Value = .@"{default}";\n')
        out.append('    pub const runs = [_]u32{\n')
        out += ['    ' + r for r in rows(runs, 8, 8)]
        out.append('    };\n};\n')
    for zname, values in (('lead_canonical_combining_class', lead), ('trail_canonical_combining_class', trail)):
        out.append(f'\npub const {zname} = struct {{\n    pub const runs = [_]u32{{\n')
        out += ['    ' + r for r in rows(runs_of(values, 11), 8, 8)]
        out.append('    };\n};\n')
    output.write_text(''.join(out), encoding='utf8', newline='\n')
    total = len(binary_runs) * 8
    print(f'{len(names)} binary properties, {len(binary_runs)} runs ({len(binary_runs) * 8} bytes)')
    for zname, _, _, values, default, runs in enumerated:
        print(f'{zname}: {len(values)} values, {len(runs)} runs, default {default}')
        total += len(runs) * 4
    print(f'about {total} bytes of runs')


if __name__ == '__main__':
    main()
