#!/usr/bin/env python3
"""Record native PostgreSQL 18 results of the introspection contract scripts.

tests/sql_conformance/introspection/schema.sql builds the shared schema;
every other script in that directory runs after it on a fresh database
(`introspection_probe`, created from template0) through one simple-query
session with TimeZone=UTC, one statement per Query message, continuing after
errors. Responses are reduced to the canonical form of
tests/sql_conformance/feature_probes.py (message order, RowDescription
name/type/typlen/typmod, command tags, SQLSTATEs, ReadyForQuery status and
DataRow text).

Object identifiers differ between servers, so after the schema is built the
OID map query (OID_MAP below) names every user object; a statement's
`{{oid:schema.relation}}` placeholders are replaced by that relation's OID
before it is sent, and every run of digits in a DataRow cell that is a user
OID is replaced by `<kind:name>`. The contract does the same on ZPM.

ZPM's bootstrap superuser is `ramsql` where the oracle connects as
`postgres`: a DataRow cell that is exactly the oracle user's name is
rewritten to `ramsql`. Roles named `w6c_*` that a script creates are
dropped after it. Rows compare in order when the statement has its own
(top-level) ORDER BY; a statement preceded by `-- @unordered` compares
its rows as a multiset even then (its order is not total).

Writes tests/test_sql_introspection_cases.sig. Development tool; Python
stdlib only (the wire client of verify_feature_oracle.py).
"""
import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'tests' / 'sql_conformance'))
import feature_probes as fp  # noqa: E402
import verify_feature_oracle as oracle  # noqa: E402

SCRIPTS = ROOT / 'tests' / 'sql_conformance' / 'introspection'
OUTPUT = ROOT / 'tests' / 'test_sql_introspection_cases.sig'
PROBE_DB = 'introspection_probe'

# Every user object's OID and a server-independent name. Kept in one line:
# the contract sends the same text to ZPM.
OID_MAP = (
    "SELECT c.oid, 'class:' || n.nspname || '.' || c.relname FROM pg_catalog.pg_class c "
    "JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.oid >= 16384 "
    "UNION ALL SELECT t.oid, 'type:' || n.nspname || '.' || t.typname FROM pg_catalog.pg_type t "
    "JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace WHERE t.oid >= 16384 "
    "UNION ALL SELECT p.oid, 'proc:' || p.proname FROM pg_catalog.pg_proc p WHERE p.oid >= 16384 "
    "UNION ALL SELECT oid, 'nsp:' || nspname FROM pg_catalog.pg_namespace WHERE oid >= 16384 "
    "UNION ALL SELECT oid, 'con:' || conname FROM pg_catalog.pg_constraint WHERE oid >= 16384 "
    "UNION ALL SELECT oid, 'trigger:' || tgname FROM pg_catalog.pg_trigger WHERE oid >= 16384")


def top_level_order_by(source):
    """True when ORDER BY appears outside parentheses and literals (the
    statement's own ordering, not a subquery's or an aggregate's)."""
    depth, quote, at = 0, None, 0
    upper = source.upper()
    while at < len(source):
        char = source[at]
        if quote:
            if char == quote:
                quote = None
        elif char in "'\"":
            quote = char
        elif char == '(':
            depth += 1
        elif char == ')':
            depth -= 1
        elif depth == 0 and upper.startswith('ORDER BY', at) and (at == 0 or not upper[at - 1].isalnum()):
            return True
        at += 1
    return False


def statements(text):
    """[(source, unordered)] of a script: one statement per `;` line end."""
    out, current, unordered = [], [], False
    for line in text.splitlines():
        line = line.rstrip()
        if not current and line.strip() == '-- @unordered':
            unordered = True
            continue
        if not current and (not line.strip() or line.strip().startswith('--')):
            continue
        current.append(line)
        joined = '\n'.join(current)
        if line.endswith(';') and fp._dollar_balanced(joined):
            out.append((joined[:-1], unordered))
            current, unordered = [], False
    if current:
        raise SystemExit('unterminated statement: ' + '\n'.join(current))
    return out


def sig_string(value):
    out = ['"']
    for byte in value.encode('utf8'):
        if byte in (0x22, 0x5c):
            out.append('\\' + chr(byte))
        elif byte < 0x20 or byte >= 0x7f:
            out.append('\\x%02x' % byte)
        else:
            out.append(chr(byte))
    out.append('"')
    return ''.join(out)


class Recorder:
    def __init__(self, session, user):
        self.session = session
        self.user = user.encode()
        self.names = {}
        self.oids = {}

    def load_map(self):
        self.names, self.oids = {}, {}
        for oid, name in self.session.rows(OID_MAP):
            self.names[oid] = name
            self.oids.setdefault(name.decode(), oid.decode())

    def substitute(self, source):
        def oid(match):
            key = 'class:' + match.group(1)
            if key not in self.oids:
                raise SystemExit('no OID for ' + key)
            return self.oids[key]
        return re.sub(r'\{\{oid:([^}]+)\}\}', oid, source)

    def cell(self, value):
        if value == self.user:
            return b'ramsql'
        return re.sub(rb'(?<!\d)\d{5,10}(?!\d)', lambda m: b'<' + self.names[m.group(0)] + b'>' if m.group(0) in self.names else m.group(0), value)

    def canonical(self, source):
        """verify_feature_oracle.Session.canonical with the OID rewrite."""
        segments = self.session.raw(self.substitute(source))
        status = segments[-1][1]
        parts, rows, mark_parts, mark_rows = [], [], 0, 0
        for kind, value in segments:
            if kind == 'D':
                rows.append(b'|'.join(b'\\N' if cell is None else fp.esc(self.cell(cell)) for cell in value))
                continue
            if kind == 'E':
                del parts[mark_parts:]
                del rows[mark_rows:]
            if kind == 'T':
                cols = []
                for name, oid, size, modifier in value:
                    typ = str(oid).encode() if oid < fp.FIRST_USER_OID else b'#' + str(oid).encode()
                    cols.append(fp.esc(name) + b'/' + typ + b'/' + str(size).encode() + b'/' + str(modifier).encode())
                parts.append(b'T:' + b','.join(cols))
            elif kind == 'C':
                parts.append(b'C:' + fp.esc(value))
            elif kind == 'E':
                parts.append(b'E:' + value)
            elif kind == 'I':
                parts.append(b'I')
            else:
                parts.append(b'Z:' + value)
            if kind != 'T':
                mark_parts, mark_rows = len(parts), len(rows)
        head = b';'.join(parts)

        def identity(match):
            if status == b'E':
                return b'@?'
            return oracle.identity_text(self.session.rows(fp.IDENTITY_SQL.format(oid=int(match.group(1)))))
        head = re.sub(rb'(?<!\\)#(\d+)', identity, head)
        return {'head': head.decode('utf8'), 'rows': [r.decode('utf8') for r in rows]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=55491)
    parser.add_argument('--user', default='postgres')
    parser.add_argument('--admin-database', default='postgres')
    args = parser.parse_args()
    admin = oracle.Session(args.port, args.user, args.admin_database, timezone=None)
    version = admin.rows('SELECT version()')[0][0].decode()
    if not admin.rows('SHOW server_version_num')[0][0].decode().startswith('18'):
        raise SystemExit('the introspection scripts are recorded against PostgreSQL 18')

    def cleanup():
        admin.raw(f'DROP DATABASE IF EXISTS {PROBE_DB} WITH (FORCE)')
        for (name,) in admin.rows("SELECT rolname FROM pg_catalog.pg_roles WHERE rolname LIKE 'w6c\_%'"):
            admin.raw('DROP ROLE ' + name.decode())

    schema = statements((SCRIPTS / 'schema.sql').read_text(encoding='utf8'))
    scripts = []
    try:
        for path in sorted(SCRIPTS.glob('*.sql')):
            if path.name == 'schema.sql':
                continue
            cleanup()
            admin.raw(f'CREATE DATABASE {PROBE_DB} TEMPLATE template0')
            session = oracle.Session(args.port, args.user, PROBE_DB)
            recorder = Recorder(session, args.user)
            recorded = []
            try:
                for source, _ in schema:
                    result = recorder.canonical(source)
                    if 'E:' in result['head']:
                        raise SystemExit('schema statement failed: ' + source + ' ' + result['head'])
                recorder.load_map()
                for source, unordered in statements(path.read_text(encoding='utf8')):
                    result = recorder.canonical(source)
                    ordered = not unordered and top_level_order_by(source)
                    recorded.append((source, result['head'], result['rows'], ordered))
                    # DDL in a script can add objects later statements name.
                    recorder.load_map()
            finally:
                session.close()
            scripts.append((path.stem, recorded))
            print(path.name, len(recorded), 'statements', flush=True)
    finally:
        cleanup()
        admin.close()

    out = []
    out.append('//! GENERATED by tools/capture_sql_introspection.py from')
    out.append('//! tests/sql_conformance/introspection/*.sql against ' + version.split(' (')[0] + '.')
    out.append('//! Do not edit by hand. The oracle user `postgres` is ZPM\'s `ramsql`;')
    out.append('//! `<kind:name>` stands for a user object\'s OID (see the tool).')
    out.append('pub const Statement = struct { source: []const u8, head: []const u8, rows: []const []const u8, ordered: bool };')
    out.append('pub const Script = struct { name: []const u8, statements: []const Statement };')
    out.append('pub const database = ' + sig_string(PROBE_DB) + ';')
    out.append('pub const oid_map = ' + sig_string(OID_MAP) + ';')
    out.append('pub const schema = [_][]const u8{')
    for source, _ in schema:
        out.append('    ' + sig_string(source) + ',')
    out.append('};')
    out.append('pub const scripts = [_]Script{')
    for name, recorded in scripts:
        out.append('    .{ .name = ' + sig_string(name) + ', .statements = &.{')
        for source, head, rows, ordered in recorded:
            row_text = ', '.join(sig_string(row) for row in rows)
            out.append('        .{ .source = ' + sig_string(source) + ', .head = ' + sig_string(head) +
                       ', .rows = &.{' + row_text + '}, .ordered = ' + ('true' if ordered else 'false') + ' },')
        out.append('    } },')
    out.append('};')
    OUTPUT.write_text('\n'.join(out) + '\n', encoding='utf8', newline='\n')
    print('wrote', OUTPUT)


if __name__ == '__main__':
    main()
