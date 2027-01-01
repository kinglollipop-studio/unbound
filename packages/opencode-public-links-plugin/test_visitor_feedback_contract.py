#!/usr/bin/env python3
"""Run the same Apple visitor feedback contract through both native RPC namespaces."""
import argparse
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_guarded_2_6_7 as public
from named import test_named_2_6_7 as invited


def assert_contract(rpc, target, tap, current, opened, set_state):
    set_state("current")
    assert rpc("readVisitorComment", target) == (200, {"output": {"status": "current", "comment": current}})
    assert rpc("resolveVisitorAlert", tap) == (200, {"output": opened})

    set_state("unavailable")
    status, answer = rpc("readVisitorComment", target)
    assert status == 200 and set(answer["output"]) == {"problem"} and answer["output"]["problem"], answer

    set_state("deleted")
    assert rpc("readVisitorComment", target) == (200, {"output": {"status": "deleted", "comment": None}})
    assert rpc("resolveVisitorAlert", tap) == (200, {"output": {
        **opened, "commentDeleted": True, "comment": None, "problem": None,
    }})


def check(test, binary):
    for name, run in (("public", public.main), ("invited", invited.main)):
        with test.subTest(namespace=name):
            run(binary, contract=assert_contract)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stock_binary")
    args = parser.parse_args()
    class VisitorFeedbackContract(unittest.TestCase):
        def test_both_namespaces(self):
            check(self, args.stock_binary)

    raise SystemExit(not unittest.TextTestRunner().run(
        unittest.defaultTestLoader.loadTestsFromTestCase(VisitorFeedbackContract)).wasSuccessful())
