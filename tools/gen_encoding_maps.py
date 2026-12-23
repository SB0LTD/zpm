"""Decodes PostgreSQL's src/backend/utils/mb/Unicode radix-tree map files
(used as data only) into code mappings: emits src/core/sql/encoding_maps.sig
with run-length tables for both directions of each encoding.

Usage: python -I tools/gen_encoding_maps.py <map-dir> <out.sig> NAME=file_to_utf8.map:utf8_to_file.map ...
"""
import re, sys, os

def parse(path):
    text = open(path, encoding='utf-8').read()
    text = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
    m = re.search(r'pg_mb_radix_tree\s+\w+\s*=\s*\{(.*?)\};', text, re.S)
    fields = [f.strip() for f in m.group(1).split(',')]
    chars16_name, chars32_name = fields[0], fields[1]
    nums = [int(x, 16) for x in fields[2:]]
    names = ['b1root', 'b1_lower', 'b1_upper', 'b2root', 'b2_1_lower', 'b2_1_upper', 'b2_2_lower', 'b2_2_upper',
             'b3root', 'b3_1_lower', 'b3_1_upper', 'b3_2_lower', 'b3_2_upper', 'b3_3_lower', 'b3_3_upper',
             'b4root', 'b4_1_lower', 'b4_1_upper', 'b4_2_lower', 'b4_2_upper', 'b4_3_lower', 'b4_3_upper', 'b4_4_lower', 'b4_4_upper']
    rt = dict(zip(names, nums))
    table_name = chars32_name if chars32_name != 'NULL' else chars16_name
    t = re.search(r'\b' + re.escape(table_name) + r'\s*\[\d+\]\s*=\s*\{(.*?)\};', text, re.S)
    rt['table'] = [int(x, 16) for x in re.findall(r'0x[0-9a-fA-F]+', t.group(1))]
    return rt

def conv(rt, bs):
    t = rt['table']
    n = len(bs)
    if n == 1:
        b1, = bs
        if not (rt['b1_lower'] <= b1 <= rt['b1_upper']) or rt['b1_upper'] == 0: return 0
        return t[rt['b1root'] + b1 - rt['b1_lower']]
    if n == 2:
        b1, b2 = bs
        if rt['b2_1_upper'] == 0 or not (rt['b2_1_lower'] <= b1 <= rt['b2_1_upper'] and rt['b2_2_lower'] <= b2 <= rt['b2_2_upper']): return 0
        idx = t[rt['b2root'] + b1 - rt['b2_1_lower']]
        return t[idx + b2 - rt['b2_2_lower']]
    if n == 3:
        b1, b2, b3 = bs
        if rt['b3_1_upper'] == 0 or not (rt['b3_1_lower'] <= b1 <= rt['b3_1_upper'] and rt['b3_2_lower'] <= b2 <= rt['b3_2_upper'] and rt['b3_3_lower'] <= b3 <= rt['b3_3_upper']): return 0
        idx = t[rt['b3root'] + b1 - rt['b3_1_lower']]
        idx = t[idx + b2 - rt['b3_2_lower']]
        return t[idx + b3 - rt['b3_3_lower']]
    if n == 4:
        b1, b2, b3, b4 = bs
        if rt['b4_1_upper'] == 0 or not (rt['b4_1_lower'] <= b1 <= rt['b4_1_upper'] and rt['b4_2_lower'] <= b2 <= rt['b4_2_upper'] and rt['b4_3_lower'] <= b3 <= rt['b4_3_upper'] and rt['b4_4_lower'] <= b4 <= rt['b4_4_upper']): return 0
        idx = t[rt['b4root'] + b1 - rt['b4_1_lower']]
        idx = t[idx + b2 - rt['b4_2_lower']]
        idx = t[idx + b3 - rt['b4_3_lower']]
        return t[idx + b4 - rt['b4_4_lower']]
    return 0

def ranges(rt, n):
    keys = ['b%d_%d_lower' % (n, i) for i in range(1, n + 1)] if n > 1 else ['b1_lower']
    if n == 1:
        return [range(rt['b1_lower'], rt['b1_upper'] + 1)]
    return [range(rt['b%d_%d_lower' % (n, i)], rt['b%d_%d_upper' % (n, i)] + 1) for i in range(1, n + 1)]

def enumerate_map(rt):
    import itertools
    out = {}
    for n in (1, 2, 3, 4):
        upper = rt['b1_upper'] if n == 1 else rt['b%d_1_upper' % n]
        if upper == 0: continue
        for bs in itertools.product(*ranges(rt, n)):
            v = conv(rt, bs)
            if v:
                code = 0
                for b in bs: code = (code << 8) | b
                out[code] = v
    return out

def utf8_value_to_cp(v):
    b = v.to_bytes((v.bit_length() + 7) // 8, 'big')
    return ord(b.decode('utf-8'))

def runs(pairs):
    out = []
    for a, b in sorted(pairs):
        if out and a == out[-1][0] + out[-1][2] and b == out[-1][1] + out[-1][2]:
            out[-1][2] += 1
        else:
            out.append([a, b, 1])
    return out

def pack(code):
    """A character's code as 16 bits: two-byte codes (lead 0xa1-0xfe) and
    SS2 codes (0x8e xx) as themselves, SS3 codes (0x8f xx yy, EUC_JP's
    JIS X 0212) as their row-cell index below 0x8e00."""
    if code > 0xffff:
        assert code >> 16 == 0x8f
        index = (((code >> 8) & 0xff) - 0xa1) * 94 + ((code & 0xff) - 0xa1)
        assert 0 <= index < 0x8e00
        return index
    assert code >= 0x8e00
    return code

def emit_array(f, name, values):
    f.write('pub const %s = [_]u16{\n' % name)
    for i in range(0, len(values), 12):
        f.write('    ' + ' '.join('0x%x,' % v for v in values[i:i + 12]) + '\n')
    f.write('};\n\n')

if __name__ == '__main__':
    mapdir, out_path = sys.argv[1], sys.argv[2]
    with open(out_path, 'w', encoding='utf-8', newline='\n') as f:
        f.write('''//! Encoding conversion maps (Layer 0): PostgreSQL 18's
//! src/backend/utils/mb/Unicode radix-tree maps, used as data and decoded
//! into sorted parallel arrays (tools/gen_encoding_maps.py; do not edit by
//! hand). A character's code is its bytes read big-endian, packed into 16
//! bits (`pack`); every mapped code point is in the BMP. `*_to_codes` /
//! `*_to_cps` map codes to code points (sorted by code), `*_from_cps` /
//! `*_from_codes` the reverse (sorted by code point).

/// A multibyte character's code as 16 bits: two-byte codes (lead byte
/// 0xa1-0xfe) and SS2 codes (0x8e xx) as themselves, SS3 codes (0x8f xx
/// yy) as the row-cell index of their last two bytes (below 0x8e00).
pub fn pack(bytes: []const u8) u16 {
    if (bytes.len == 3) return @intCast((@as(u32, bytes[1]) - 0xa1) * 94 + (@as(u32, bytes[2]) - 0xa1));
    return (@as(u16, bytes[0]) << 8) | bytes[1];
}

/// The value paired with `key` in sorted `keys`, or null.
pub fn lookup(keys: []const u16, values: []const u16, key: u32) ?u16 {
    if (key > 0xffff) return null;
    var low: usize = 0;
    var high: usize = keys.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (keys[mid] < key) low = mid + 1 else if (keys[mid] > key) high = mid else return values[mid];
    }
    return null;
}

''')
        for spec in sys.argv[3:]:
            name, files = spec.split('=')
            to_file, from_file = files.split(':')
            to_map = enumerate_map(parse(os.path.join(mapdir, to_file)))
            from_map = enumerate_map(parse(os.path.join(mapdir, from_file)))
            to_pairs = sorted((pack(c), utf8_value_to_cp(v)) for c, v in to_map.items())
            from_pairs = sorted((utf8_value_to_cp(c), pack(v)) for c, v in from_map.items())
            assert all(cp <= 0xffff for _, cp in to_pairs) and all(cp <= 0xffff for cp, _ in from_pairs)
            emit_array(f, name + '_to_codes', [a for a, _ in to_pairs])
            emit_array(f, name + '_to_cps', [b for _, b in to_pairs])
            emit_array(f, name + '_from_cps', [a for a, _ in from_pairs])
            emit_array(f, name + '_from_codes', [b for _, b in from_pairs])
            print(name, len(to_pairs), len(from_pairs))
