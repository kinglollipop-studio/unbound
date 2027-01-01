import unittest

from path_classifier import PathPolicyError, classify


class PathClassifierTests(unittest.TestCase):
    def test_exact_tsv_keeps_all_four_distinct_actions(self):
        policy = (
            "# Sample classification\n\n"
            "include\tplots/figure.svg\n"
            "omit\tlogs/raw.txt\n"
            "replace\tindex.txt\n"
            "add\tcredits.txt\n"
        )
        self.assertEqual(
            classify(policy, ["plots/figure.svg", "logs/raw.txt", "index.txt"]),
            {"include": {"plots/figure.svg"}, "omit": {"logs/raw.txt"},
             "replace": {"index.txt"}, "add": {"credits.txt"}},
        )

    def test_pattern_includes_a_new_file_in_its_literal_directory(self):
        rules = classify("include-pattern\tplots/figure-*.svg", ["plots/figure-new.svg"])
        self.assertEqual(rules["include"], {"plots/figure-new.svg"})

    def test_unknown_files_refused_at_nearby_boundaries(self):
        for path in ("plots/nested/figure-a.svg", "plots/figure-a.png", "plots/other.svg", "plots2/figure-a.svg"):
            with self.subTest(path=path):
                with self.assertRaisesRegex(PathPolicyError, "unclassified Git paths") as result:
                    classify("include-pattern\tplots/figure-*.svg", ["plots/figure-new.svg", path])
                self.assertIn(repr(path), str(result.exception))
                self.assertNotIn("figure-new.svg", str(result.exception))

    def test_exact_conflict_requires_a_named_exception(self):
        policy = "include-pattern\tplots/figure-*.svg\nomit\tplots/figure-draft.svg\n"
        paths = ["plots/figure-draft.svg", "plots/figure-poster.svg"]
        with self.assertRaisesRegex(PathPolicyError, "declare an explicit exception"):
            classify(policy, paths)
        rules = classify(policy + "except\tplots/figure-*.svg\tplots/figure-draft.svg", paths)
        self.assertEqual(rules["include"], {"plots/figure-poster.svg"})
        self.assertEqual(rules["omit"], {"plots/figure-draft.svg"})

    def test_overlaps_fail_even_when_no_tracked_path_matches(self):
        for second in ("include-pattern", "omit-pattern"):
            with self.subTest(second=second):
                with self.assertRaisesRegex(PathPolicyError, "overlapping patterns"):
                    classify(f"include-pattern\tplots/figure-*.svg\n{second}\tplots/figure-test*.svg", [])

    def test_exact_only_unknown_stale_and_tracked_add_are_all_reported(self):
        with self.assertRaisesRegex(PathPolicyError, "unclassified Git paths") as result:
            classify("omit\tretired.txt\nadd\tcredits.txt", ["unexpected.txt", "credits.txt"])
        message = str(result.exception)
        self.assertIn("classification no longer in Git:\n  'retired.txt'", message)
        self.assertIn("overlay-only path now tracked in Git:\n  'credits.txt'", message)
        self.assertIn("'unexpected.txt'", message)

    def test_an_exception_cannot_remove_the_need_for_an_exact_decision(self):
        policy = "include-pattern\tplots/figure-*.svg\nexcept\tplots/figure-*.svg\tplots/figure-draft.svg"
        with self.assertRaisesRegex(PathPolicyError, "exception requires an exact tracked-path decision"):
            classify(policy, ["plots/figure-draft.svg"])

    def test_unsafe_exact_paths_are_rejected_in_rules_and_source(self):
        for path in ("../other.txt", "/plots/figure.svg", "plots/.GiT/config", "plots/figure.svg."):
            with self.subTest(path=path):
                with self.assertRaisesRegex(PathPolicyError, "not an exact portable file path"):
                    classify(f"include\t{path}", [])
                with self.assertRaisesRegex(PathPolicyError, "not an exact portable file path"):
                    classify("", [path])

    def test_invalid_patterns_cannot_select_a_whole_directory(self):
        for pattern in ("*.svg", "plots/*.svg", "plots/**/figure-*.svg", "plots/figure-*[x].svg"):
            with self.subTest(pattern=pattern):
                with self.assertRaisesRegex(PathPolicyError, "invalid pattern"):
                    classify(f"include-pattern\t{pattern}", [])

    def test_materializing_actions_does_not_skip_consumer_checks(self):
        def check(decisions):
            self.assertEqual(decisions["replace"], {"index.txt"})
            return [("fixture missing an input", {"index.txt"})]

        with self.assertRaisesRegex(PathPolicyError, "unclassified Git paths") as result:
            classify("replace\tindex.txt", ["index.txt", "unexpected.txt"], extra_checks=check)
        self.assertIn("fixture missing an input:\n  'index.txt'", str(result.exception))

    def test_duplicate_actions_do_not_silently_override_each_other(self):
        with self.assertRaisesRegex(PathPolicyError, "duplicate classification"):
            classify("include\tindex.txt\nomit\tindex.txt", ["index.txt"])


if __name__ == "__main__":
    unittest.main()
