"""Test the oracle machinery's semantic comparison and protocol boundaries."""
import copy
import hashlib
import json
from pathlib import Path
import struct
import unittest
from audit import FIRST_USER_OID, Pg, equivalent
import feature_probes
from generate_contracts import literal
from verify_quantified_oracle import matrix
from verify_row_oracle import matrix as row_matrix
from verify_membership_oracle import matrix as membership_matrix
from verify_between_oracle import matrix as between_matrix
from verify_like_oracle import matrix as like_matrix


def result(rows):
    return {'columns': [['v', 23, 4, -1, 0]], 'rows': rows,
            'command': 'SELECT 2', 'error': None, 'transaction': 'T'}


class FragmentedSocket:
    def __init__(self, data):
        self.data = data
        self.sent = b''

    def recv(self, count):
        # Real TCP may split every field across reads.
        chunk, self.data = self.data[:1], self.data[1:]
        return chunk

    def sendall(self, data):
        self.sent += data


def message(kind, body):
    return kind + struct.pack('!I', len(body) + 4) + body


class AuditTests(unittest.TestCase):
    def test_user_type_metadata_compares_identity_and_wire_shape(self):
        oracle = result([["a"]])
        oracle["columns"] = [["v", 17000, 4, -1, 0]]
        oracle["user_types"] = {"17000": ["public", "flavor", "e"]}
        candidate = copy.deepcopy(oracle)
        candidate["columns"][0][1] = 16388
        candidate["user_types"] = {"16388": ["public", "flavor", "e"]}
        self.assertTrue(equivalent([oracle], [candidate], True))
        candidate["user_types"]["16388"] = ["other", "flavor", "e"]
        self.assertFalse(equivalent([oracle], [candidate], True))
        candidate["user_types"] = {}
        self.assertFalse(equivalent([oracle], [candidate], True))
        candidate["user_types"] = {"16388": ["public", "flavor", "e"]}
        candidate["columns"][0][2] = -1
        self.assertFalse(equivalent([oracle], [candidate], True))

    def test_generated_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'generated_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['extra_probes'], 52)
        for key, path in [('contract_sha256', root.parent / 'test_sql_generated_restrictions.sig'),
                          ('oracle_script_sha256', root / 'verify_generated_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())

    def test_sources_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'sources_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['extra_probes'], 30)
        for key, path in [('contract_sha256', root.parent / 'test_sql_expression_sources.sig'),
                          ('oracle_script_sha256', root / 'verify_sources_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())

    def test_like_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'like_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['matrix_queries'], 8120)
        self.assertEqual(report['extra_probes'], 44)
        for key, path in [('contract_sha256', root.parent / 'test_sql_like_escape.sig'),
                          ('oracle_script_sha256', root / 'verify_like_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())
        digest, count = 14695981039346656037, 0
        for query, wanted in like_matrix():
            for byte in query.encode() + bytes([int(wanted)]):
                digest = ((digest ^ byte) * 1099511628211) & ((1 << 64) - 1)
            count += 1
        self.assertEqual(count, 8120)
        self.assertEqual(f'{digest:x}', report['matrix_fnv64'])

    def test_between_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'between_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['matrix_queries'], 8910)
        self.assertEqual(report['extra_probes'], 62)
        for key, path in [('contract_sha256', root.parent / 'test_sql_between.sig'),
                          ('oracle_script_sha256', root / 'verify_between_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())
        digest, count = 14695981039346656037, 0
        for query, wanted in between_matrix():
            for byte in query.encode() + bytes([2 if wanted is None else int(wanted)]):
                digest = ((digest ^ byte) * 1099511628211) & ((1 << 64) - 1)
            count += 1
        self.assertEqual(count, 8910)
        self.assertEqual(f'{digest:x}', report['matrix_fnv64'])

    def test_row_null_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'row_null_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['extra_probes'], 43)
        for key, path in [('contract_sha256', root.parent / 'test_sql_row_null_candidates.sig'),
                          ('oracle_script_sha256', root / 'verify_row_null_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())

    def test_membership_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'membership_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['matrix_queries'], 2916)
        self.assertEqual(report['extra_probes'], 42)
        for key, path in [('contract_sha256', root.parent / 'test_sql_row_membership.sig'),
                          ('oracle_script_sha256', root / 'verify_membership_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())
        digest, count = 14695981039346656037, 0
        for query, wanted in membership_matrix():
            for byte in query.encode() + bytes([2 if wanted is None else int(wanted)]):
                digest = ((digest ^ byte) * 1099511628211) & ((1 << 64) - 1)
            count += 1
        self.assertEqual(count, 2916)
        self.assertEqual(f'{digest:x}', report['matrix_fnv64'])

    def test_nullif_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'nullif_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(len(report['cases']), 24)
        self.assertTrue(all(case['pass'] for case in report['cases']))
        for key, path in [('contract_sha256', root.parent / 'test_sql_nullif_types.sig'),
                          ('oracle_script_sha256', root / 'verify_nullif_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())

    def test_row_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'row_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['matrix_queries'], 4160)
        for key, path in [('contract_sha256', root.parent / 'test_sql_row_predicates.sig'),
                          ('oracle_script_sha256', root / 'verify_row_oracle.py')]:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())
        digest, count = 14695981039346656037, 0
        for query, wanted in row_matrix():
            for byte in query.encode() + bytes([2 if wanted is None else int(wanted)]):
                digest = ((digest ^ byte) * 1099511628211) & ((1 << 64) - 1)
            count += 1
        self.assertEqual(count, 4160)
        self.assertEqual(f'{digest:x}', report['matrix_fnv64'])
        # Nested records are supported since B11 wave 6 (records lane), so the
        # constructor-predicate contract has no unsupported examples left.
        self.assertEqual(report['unsupported_examples'], [])

    def test_quantified_oracle_identity(self):
        root = Path(__file__).parent
        report = json.loads((root / 'quantified_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(report['failures'], [])
        self.assertEqual(report['matrix_queries'], 1152)
        paths = [('contract_sha256', root.parent / 'test_sql_quantified.sig'),
                 ('oracle_script_sha256', root / 'verify_quantified_oracle.py')]
        for key, path in paths:
            self.assertEqual(report[key], hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest())
        digest, count = 14695981039346656037, 0
        for query, wanted in matrix():
            for byte in query.encode() + bytes([2 if wanted is None else int(wanted)]):
                digest = ((digest ^ byte) * 1099511628211) & ((1 << 64) - 1)
            count += 1
        self.assertEqual(count, report['matrix_queries'])
        self.assertEqual(f'{digest:x}', report['matrix_fnv64'])

    def test_inventory_and_oracle_are_consistent(self):
        root = Path(__file__).parent
        content = (root / 'cases.json').read_bytes().replace(b'\r\n', b'\n')
        manifest = json.loads(content)
        evidence = json.loads((root / 'postgres18_oracle.json').read_text(encoding='utf8'))
        self.assertEqual(hashlib.sha256(content).hexdigest(), evidence['manifest_sha256'])
        ids = [case['id'] for case in manifest['cases']]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(set(ids), {case['id'] for case in evidence['cases']})
        cases = {case['id']: case for case in manifest['cases']}
        for case in evidence['cases']:
            if case['status'] == 'oracle_valid':
                source = cases[case['id']]
                commands = manifest['fixtures'][source['setup']] + source['statements']
                self.assertEqual(len(commands) + 1, len(case['oracle']))
                self.assertFalse(any(result['error'] for result in case['oracle']))
                for result in case['oracle']:
                    self.assertTrue(all(len(row) == len(result['columns']) for row in result['rows']))

    def test_bag_multiplicity_and_nulls(self):
        a = [result([[None], ['1'], ['1']])]
        b = [result([['1'], [None], ['1']])]
        self.assertTrue(equivalent(a, b, False))
        self.assertFalse(equivalent(a, b, True))
        self.assertFalse(equivalent(a, [result([[None], ['1'], ['2']])], False))
        self.assertFalse(equivalent(a, [result([['NULL'], ['1'], ['1']])], False))

    def test_matching_errors_never_pass_positive_case(self):
        a = result([])
        a['error'] = {'sqlstate': '42601', 'message': 'syntax error'}
        self.assertFalse(equivalent([a], [copy.deepcopy(a)], False))

    def test_type_typmod_name_format_transaction_and_tag(self):
        a = result([['1']])
        for field, value in [('command', 'INSERT 0 1'), ('transaction', 'I')]:
            b = copy.deepcopy(a)
            b[field] = value
            self.assertFalse(equivalent([a], [b], False))
        for index, value in enumerate(['other', 20, 8, 12, 1]):
            b = copy.deepcopy(a)
            b['columns'][0][index] = value
            self.assertFalse(equivalent([a], [b], False))

    def test_fragmented_wire_null_empty_and_utf8(self):
        description = struct.pack('!H', 1) + b'v\0' + struct.pack('!IhIhih', 0, 0, 25, -1, -1, 0)
        data = message(b'T', description)
        for text in [None, b'', 'שלום'.encode()]:
            body = struct.pack('!Hi', 1, -1 if text is None else len(text)) + (text or b'')
            data += message(b'D', body)
        data += message(b'C', b'SELECT 3\0') + message(b'Z', b'T')
        pg = Pg.__new__(Pg)
        pg.sock = FragmentedSocket(data)
        response = pg.query('SELECT v')
        self.assertEqual(response['columns'], [['v', 25, -1, -1, 0]])
        self.assertEqual(response['rows'], [[None], [''], ['שלום']])
        self.assertEqual(response['transaction'], 'T')
        self.assertTrue(pg.sock.sent.startswith(b'Q'))

    def test_copy_stream_compares_formats_and_data_independent_of_frames(self):
        header = message(b'H', struct.pack('!BHHH', 0, 2, 0, 0))
        tail = message(b'c', b'') + message(b'C', b'COPY 1\0') + message(b'Z', b'T')
        pg = Pg.__new__(Pg)
        pg.sock = FragmentedSocket(header + message(b'd', b'"a","b"\n') + tail)
        first = pg.query('COPY sample TO STDOUT WITH (FORMAT CSV)')
        pg.sock = FragmentedSocket(header + message(b'd', b'"a",') + message(b'd', b'"b"\n') + tail)
        second = pg.query('COPY sample TO STDOUT WITH (FORMAT CSV)')
        self.assertEqual(first['copy'], {'formats': [0, 0, 0], 'hex': b'"a","b"\n'.hex()})
        self.assertTrue(equivalent([first], [second], True))
        second['copy']['hex'] = b'a,"b"\n'.hex()
        self.assertFalse(equivalent([first], [second], True))
        pg.sock = FragmentedSocket(header + tail[5:])
        with self.assertRaisesRegex(ValueError, 'Incomplete COPY output'):
            pg.query('COPY sample TO STDOUT')

    def test_explain_structure_compares_cardinality_across_different_plans(self):
        baseline = dict(result([['[{"Plan":{"Node Type":"Index Scan","Actual Rows":1.00,"Actual Loops":1}}]']]),
                        command='EXPLAIN', columns=[['QUERY PLAN', 114, -1, -1, 0]])
        current = dict(baseline, rows=[['[{"Plan":{"Node Type":"Sequential Scan","Actual Rows":1,"Actual Loops":1}}]']])
        self.assertTrue(equivalent([baseline], [current], False, 'explain_structure'))
        for invalid in [current['rows'][0][0].replace('Rows":1', 'Rows":2'),
                        current['rows'][0][0].replace('Loops":1', 'Loops":0'), '[]', None]:
            self.assertFalse(equivalent([baseline], [dict(current, rows=[[invalid]])], False, 'explain_structure'))

    def test_error_fields_and_connection_loss(self):
        self.assertEqual(Pg.error(b'SERROR\0C22012\0Mdivision by zero\0\0'),
                         {'sqlstate': '22012', 'message': 'division by zero'})
        pg = Pg.__new__(Pg)
        pg.sock = FragmentedSocket(b'D\x00')
        with self.assertRaises(ConnectionError):
            pg.message()

    def test_sig_utf8_and_escaping(self):
        self.assertEqual(literal(None), 'null')
        self.assertEqual(literal('"\\\n'), '"\\x22\\x5c\\x0a"')
        self.assertEqual(literal('א'), '"\\xd7\\x90"')

    def test_type_identity_oracle_covers_every_allocated_column(self):
        root = Path(__file__).parent
        oracle = json.loads((root / 'postgres18_oracle.json').read_text(encoding='utf8'))
        recorded = json.loads((root / 'type_identity_oracle.json').read_text(encoding='utf8'))
        manifest = json.loads((root / 'cases.json').read_text(encoding='utf8'))
        self.assertEqual(recorded['manifest_sha256'], oracle['manifest_sha256'])
        self.assertNotIn('failures', recorded)
        scopes = {case['id']: case['scope'] for case in manifest['cases']}
        wanted = {}
        for case in oracle['cases']:
            if case.get('status') != 'oracle_valid' or scopes[case['id']] != 'transaction':
                continue
            for index, statement in enumerate(case['oracle'][1:]):
                for position, column in enumerate(statement['columns']):
                    if column[1] >= FIRST_USER_OID:
                        wanted.setdefault(case['id'], set()).add((str(index), str(position)))
        found = {case: {(index, position) for index, columns in statements.items() for position in columns}
                 for case, statements in recorded['cases'].items()}
        self.assertEqual(wanted, found)
        for statements in recorded['cases'].values():
            for columns in statements.values():
                for namespace, name, kind in columns.values():
                    self.assertTrue(namespace and name)
                    self.assertIn(kind, ('b', 'c', 'd', 'e', 'm', 'p', 'r'))

    def test_feature_probe_oracle_scoreboard_and_contract_agree(self):
        probes = feature_probes.load_probes()
        digest = feature_probes.probes_digest(probes)
        oracle = json.loads(feature_probes.ORACLE.read_text(encoding='utf8'))
        self.assertEqual(oracle['probes_sha256'], digest)
        self.assertEqual([p['id'] for p in oracle['probes']], [p['id'] for p in probes])
        self.assertTrue(all(p['stable'] and len(p['statements']) for p in oracle['probes']))
        contract = (feature_probes.ROOT.parent / 'test_sql_features.sig').read_text(encoding='utf8')
        self.assertIn('Probes sha256: ' + digest, contract)
        status = json.loads(feature_probes.STATUS.read_text(encoding='utf8'))
        results = status['probe_results']
        self.assertEqual(sorted(results['pass'] + results['fail']), sorted(p['id'] for p in probes))
        features = feature_probes.load_features()
        self.assertEqual(list(status['features']), [f['id'] for f in features])
        for feature in features:
            entry = status['features'][feature['id']]
            if entry['applicability'] == 'in_scope':
                self.assertTrue(feature['postgres_supported'])
                self.assertIn(entry['status'], ('closed', 'partial', 'open'))
                self.assertTrue(entry['evidence'], feature['id'])
                passed = [p for p in entry['evidence'] if p in results['pass']]
                expected = 'closed' if len(passed) == len(entry['evidence']) else 'partial' if passed else 'open'
                self.assertEqual(entry['status'], expected, feature['id'])
            else:
                self.assertEqual(entry['status'], 'not_applicable')

    def test_feature_canonical_escaping(self):
        self.assertEqual(feature_probes.esc(b'a|b,c/d;e#f\\g\n\x7f'),
                         b'a\\|b\\,c\\/d\\;e\\#f\\\\g\\x0a\\x7f')
        self.assertEqual(feature_probes.esc('é'.encode()), 'é'.encode())


if __name__ == '__main__':
    unittest.main()
