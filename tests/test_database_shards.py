"""Negative controls for CI completeness; synthetic receipts are not SQL evidence."""
import copy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import database_shards as shards


class ShardContracts(unittest.TestCase):
    def setUp(self):
        self.source = 'const test_sql = try ctx.addStep("test-sql", "SQL", &noop);\n'
        self.source += 'try ctx.addDependency(test_all, test_sql);\n'
        for name in shards.PLATFORM_STEPS:
            self.source += f'const group = try ctx.addStep("{name}", "group", &noop);\n'
        for index in range(70):
            self.source += f'_ = try addContract(ctx, test_sql, "contract-{index}", "test.sig", &.{{}});\n'
        self.expected = shards.plan(self.source, "")
        self.receipts = [dict(source="a" * 40, workflow_run="123", platform=platform,
            shard=part, plan=self.expected, selected=names, passed=True,
            sig_release="synthetic-toolchain", sig_archive_sha256="b" * 64,
            compiler="synthetic-sig", lib="synthetic-lib",
            commands=[dict(steps=batch, argv=shards.invocation("synthetic-sig", "synthetic-lib", platform, batch), returncode=0)
                      for batch in shards.batches(names)])
            for platform in shards.PLATFORMS for part, names in self.expected["shards"].items()]

    def verify(self, receipts=None, matrix_result="success"):
        return shards.verify(self.receipts if receipts is None else receipts,
                             self.expected, "a" * 40, "123", matrix_result)

    def test_all_contracts_once_and_old_runner_request_bound(self):
        names = [name for key in shards.SHARDS[:4] for name in self.expected["shards"][key]]
        self.assertEqual(len(names), 70)
        self.assertEqual(len(set(names)), 70)
        self.assertTrue(all(len(batch) <= 32 for batch in shards.batches(names)))
        self.assertTrue(self.verify()["passed"])

    def test_new_contract_is_included_without_manual_inventory_edit(self):
        changed = shards.plan(self.source + '\n_ = try addContract(ctx, test_sql, "contract-future", "future.sig", &.{});', "")
        names = [name for key in shards.SHARDS[:4] for name in changed["shards"][key]]
        self.assertEqual(len(names), 71)
        self.assertIn("run-contract-future", names)

    def test_strings_and_url_slashes_do_not_hide_membership(self):
        changed = shards.plan(self.source + '\nconst url = "https://test_sql"; _ = try addContract(ctx, test_sql, "contract-after-url", "tests/test_sql.sig", &.{});', "")
        names = [name for key in shards.SHARDS[:4] for name in changed["shards"][key]]
        self.assertEqual(len(names), 71)
        self.assertIn("run-contract-after-url", names)

    def test_unrecognized_or_duplicate_membership_refuses(self):
        for extra in ('\ntry ctx.addDependency(test_sql, other);',
                      '\n_ = try addContract(ctx, test_sql, dynamic_name, "test.sig", &.{});',
                      '\n_ = try addContract(ctx, test_sql, "contract-0", "test.sig", &.{});'):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                shards.plan(self.source + extra, "")

    def test_missing_duplicate_failed_and_skipped_matrix_refuse(self):
        with self.assertRaises(ValueError):
            self.verify(self.receipts[:-1])
        with self.assertRaises(ValueError):
            self.verify(self.receipts + [self.receipts[0]])
        with self.assertRaises(ValueError):
            self.verify(matrix_result="failure")
        for key, value in (("passed", False), ("source", "c" * 40), ("workflow_run", "124"), ("selected", [])):
            bad = copy.deepcopy(self.receipts)
            bad[0][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.verify(bad)

    def test_failed_or_omitted_invocation_refuses(self):
        bad = copy.deepcopy(self.receipts)
        bad[0]["commands"][0]["returncode"] = 1
        with self.assertRaises(ValueError):
            self.verify(bad)
        bad[0]["commands"] = []
        with self.assertRaises(ValueError):
            self.verify(bad)

    def test_changed_plan_or_toolchain_refuses(self):
        bad = copy.deepcopy(self.receipts)
        bad[0]["plan"]["build_sha256"] = "0" * 64
        with self.assertRaises(ValueError):
            self.verify(bad)
        bad = copy.deepcopy(self.receipts)
        bad[1]["sig_archive_sha256"] = "0" * 64
        with self.assertRaises(ValueError):
            self.verify(bad)

    def test_changed_safety_flags_or_argument_steps_refuse(self):
        bad = copy.deepcopy(self.receipts)
        index = bad[0]["commands"][0]["argv"].index("-Doptimize=ReleaseSafe")
        bad[0]["commands"][0]["argv"][index] = "-Doptimize=ReleaseFast"
        with self.assertRaises(ValueError):
            self.verify(bad)
        bad = copy.deepcopy(self.receipts)
        bad[0]["commands"][0]["argv"][2] = "unrelated-step"
        with self.assertRaises(ValueError):
            self.verify(bad)


if __name__ == "__main__":
    unittest.main(verbosity=2)
