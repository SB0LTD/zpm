import unittest

from ci_sample import select


class SampleTests(unittest.TestCase):
    def test_candidate_is_reproducible(self):
        lanes = ["planner", "wire", "durability", "storage"]
        picks = {select(lanes, key=f"commit-{i}") for i in range(100)}
        self.assertEqual(picks, set(lanes))
        self.assertEqual(select(lanes, key="commit"),
                         select(lanes[::-1], key="commit"))

    def test_each_rotation_cycle_visits_every_lane(self):
        lanes = ["planner", "wire", "durability", "storage"]
        cycles = [tuple(select(lanes, run_number=run) for run in range(start, start + len(lanes)))
                  for start in range(1, 40, len(lanes))]
        for cycle in cycles:
            self.assertCountEqual(cycle, lanes)
        self.assertGreater(len(set(cycles)), 1)
        self.assertEqual(select(lanes, run_number=7),
                         select(lanes[::-1], run_number=7))

    def test_rejects_bad_inputs(self):
        for args in [([], "commit", None), (["a", "a"], None, 1),
                     (["a"], None, 0), (["a"], "commit", 1), (["a"], None, None)]:
            with self.subTest(args=args), self.assertRaises(ValueError):
                select(*args)


if __name__ == "__main__":
    unittest.main()
