#!/usr/bin/env python3
"""Record native PostgreSQL error and notice fields for the messages contract.

B11 wave 6, messages lane. Programs live in `messages_programs.sql`
(`-- program <name>` headers, one statement per `;`-terminated line group,
`-- #` comments). Each program runs on a fresh database
(`w6_messages_probe`, created from template0 by an admin connection to
`w6_messages`) as the bootstrap superuser, continuing after errors. Roles
named `w6m_*` are dropped after each program.

A statement may start with `@N ` to run on session N (default 1; sessions
open on first use), `@N& ` to send it without waiting (it is expected to
wait for a lock) and `@N?;` to collect the reply of that session's pending
statement. A `-- fields <tags>` line before a statement limits the
ErrorResponse / NoticeResponse fields the contract compares (all recorded
fields otherwise); `-- skip` marks a statement ZPM does not reproduce yet
(it still runs on both sides; only its head is not compared).

Each statement is reduced to a canonical head: `T` for a RowDescription,
`C:<tag>`, `I`, `Z:<status>`, and `E:` / `N:` followed by every field of the
ErrorResponse / NoticeResponse in wire order except F, L and R (source file,
line and routine of the PostgreSQL server), each as `<tag><escaped value>`
joined by `,`. Rows are recorded as `|`-joined escaped cells. ZPM's bootstrap
superuser is named `ramsql` where PostgreSQL's is `postgres`: that one role
name is rewritten in rows and messages. The result is written as Sig data to
tests/sql_messages_oracle.sig (and as JSON with --json). Development tool;
Python stdlib only.
"""
import argparse
import json
import re
import struct
from pathlib import Path

import feature_probes as fp
import verify_feature_oracle as vfo

ROOT = Path(__file__).resolve().parent
PROGRAMS = ROOT / 'messages_programs.sql'
OUTPUT = ROOT.parent / 'sql_messages_oracle.sig'
PROBE_DB = 'w6_messages_probe'
ADMIN_DB = 'w6_messages'
BOOTSTRAP = re.compile(rb'\bpostgres\b')
SERVER_FIELDS = b'FLR'


def bootstrap(value: bytes) -> bytes:
    return BOOTSTRAP.sub(b'ramsql', value)


def fields_of(body):
    fields, offset = [], 0
    while offset < len(body) and body[offset]:
        end = body.index(0, offset + 1)
        fields.append((body[offset:offset + 1], body[offset + 1:end]))
        offset = end + 1
    return fields


class Session(vfo.Session):
    def send(self, sql):
        data = sql.encode() + b'\0'
        self.sock.sendall(b'Q' + struct.pack('!I', len(data) + 4) + data)

    def collect(self):
        parts, rows = [], []
        while True:
            kind, body = self.message()
            if kind == b'T':
                parts.append(b'T')
            elif kind == b'D':
                count = struct.unpack('!H', body[:2])[0]
                offset, cells = 2, []
                for _ in range(count):
                    size = struct.unpack('!i', body[offset:offset + 4])[0]
                    offset += 4
                    if size == -1:
                        cells.append(b'\\N')
                    else:
                        cells.append(fp.esc(bootstrap(body[offset:offset + size])))
                        offset += size
                rows.append(b'|'.join(cells))
            elif kind == b'C':
                parts.append(b'C:' + fp.esc(body.rstrip(b'\0')))
            elif kind in (b'E', b'N'):
                shown = [tag + fp.esc(bootstrap(value)) for tag, value in fields_of(body) if tag not in (b'F', b'L', b'R')]
                parts.append(kind + b':' + b','.join(shown))
            elif kind == b'I':
                parts.append(b'I')
            elif kind == b'Z':
                parts.append(b'Z:' + body[:1])
                return {'head': b';'.join(parts).decode('utf8'), 'rows': [r.decode('utf8') for r in rows]}


def parse_programs():
    programs, current, pending, fields, skip = [], None, [], None, False
    for raw in PROGRAMS.read_text(encoding='utf8').splitlines():
        line = raw.rstrip()
        stripped = line.strip()
        if not pending and (stripped.startswith('-- #') or not stripped):
            continue
        if not pending and stripped.startswith('-- program '):
            current = {'name': stripped.split()[2], 'statements': []}
            programs.append(current)
            continue
        if not pending and stripped.startswith('-- fields '):
            fields = stripped.split()[2]
            continue
        if not pending and stripped == '-- skip':
            skip = True
            continue
        pending.append(line)
        text = '\n'.join(pending)
        if line.endswith(';') and fp._dollar_balanced(text):
            text = text.strip()
            session, mode = 1, 'wait'
            match = re.match(r'@(\d)([&?]?)\s*', text)
            if match:
                session = int(match.group(1))
                mode = {'': 'wait', '&': 'send', '?': 'collect'}[match.group(2)]
                text = text[match.end():]
            current['statements'].append({'sql': text, 'session': session, 'mode': mode, 'fields': fields, 'skip': skip})
            pending, fields, skip = [], None, False
    if pending:
        raise ValueError('unterminated statement')
    return programs


def cleanup(admin):
    segments = admin.raw(f'DROP DATABASE IF EXISTS {PROBE_DB} WITH (FORCE)')
    if segments[0][0] == 'E':
        raise RuntimeError('Cannot drop the probe database')
    for (name,) in admin.rows("SELECT rolname FROM pg_catalog.pg_roles WHERE rolname LIKE 'w6m\\_%'"):
        admin.raw('DROP ROLE ' + name.decode())


def run(port, user, program):
    admin = vfo.Session(port, user, ADMIN_DB, timezone=None)
    sessions = {}
    try:
        cleanup(admin)
        if admin.raw(f'CREATE DATABASE {PROBE_DB} TEMPLATE template0')[0][0] == 'E':
            raise RuntimeError('Cannot create the probe database')
        results = []
        pending = {}
        for statement in program['statements']:
            number = statement['session']
            if number not in sessions:
                sessions[number] = Session(port, user, PROBE_DB)
            session = sessions[number]
            if statement['mode'] == 'send':
                session.send(statement['sql'])
                pending[number] = len(results)
                results.append(None)
            elif statement['mode'] == 'collect':
                results[pending.pop(number)] = session.collect()
                results.append({'head': '', 'rows': []})
            else:
                session.send(statement['sql'])
                results.append(session.collect())
        if pending:
            raise RuntimeError('statement left waiting in ' + program['name'])
        return results
    finally:
        for session in sessions.values():
            session.close()
        cleanup(admin)
        admin.close()


def sig_string(text):
    return '"' + text.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n').replace('\t', '\\t') + '"'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=55491)
    parser.add_argument('--user', default='postgres')
    parser.add_argument('--json', help='also write the recordings as JSON here')
    parser.add_argument('--only', help='record only this program (prints it; writes nothing)')
    args = parser.parse_args()
    version = vfo.Session(args.port, args.user, ADMIN_DB, timezone=None)
    oracle = version.rows('SELECT version()')[0][0].decode()
    version.close()
    programs = parse_programs()
    if args.only:
        program = next(p for p in programs if p['name'] == args.only)
        for statement, result in zip(program['statements'], run(args.port, args.user, program)):
            print(statement['sql'])
            print('  ', result['head'])
            for row in result['rows']:
                print('     ', row)
        return
    out = ['//! GENERATED by tests/sql_conformance/record_messages.py from',
           '//! tests/sql_conformance/messages_programs.sql against native',
           f'//! {oracle}.',
           '//! Do not edit by hand: change the programs and re-record.',
           'pub const Mode = enum { wait, send, collect };',
           'pub const Statement = struct { source: []const u8, session: u8 = 1, mode: Mode = .wait, fields: []const u8 = "", skip: bool = false,',
           '    head: []const u8, rows: []const []const u8 };',
           'pub const Program = struct { name: []const u8, statements: []const Statement };',
           'pub const programs = [_]Program{']
    dump = []
    for program in programs:
        results = run(args.port, args.user, program)
        dump.append({'name': program['name'], 'statements': [dict(s, **r) for s, r in zip(program['statements'], results)]})
        out.append('    .{ .name = ' + sig_string(program['name']) + ', .statements = &.{')
        for statement, result in zip(program['statements'], results):
            sql = statement['sql']
            source = sql
            extra = ''
            if statement['session'] != 1:
                extra += f", .session = {statement['session']}"
            if statement['mode'] != 'wait':
                extra += f", .mode = .{statement['mode']}"
            if statement['fields']:
                extra += ', .fields = ' + sig_string(statement['fields'])
            if statement['skip']:
                extra += ', .skip = true'
            rows = ', '.join(sig_string(r) for r in result['rows'])
            out.append('        .{ .source = ' + sig_string(source) + extra + ', .head = ' + sig_string(result['head']) +
                       ', .rows = &.{' + rows + '} },')
        out.append('    } },')
    out.append('};')
    OUTPUT.write_text('\n'.join(out) + '\n', encoding='utf8', newline='\n')
    if args.json:
        Path(args.json).write_text(json.dumps(dump, indent=1, ensure_ascii=False), encoding='utf8')
    print(f'wrote {OUTPUT}')


if __name__ == '__main__':
    main()
