#!/usr/bin/env python3
"""Offline checks for @unbound/opencode-help: data, generated skill, links, labels and archive."""
import hashlib
import json
import pathlib
import re
import runpy
import sys
import tempfile
import unittest

PACKAGE = pathlib.Path(__file__).resolve().parent
REPO = PACKAGE.parents[1]
SKILL_DIR = PACKAGE / "skills/unbound-help"
GENERATE = runpy.run_path(str(PACKAGE / "generate.py"))
PACK = runpy.run_path(str(PACKAGE / "pack.py"))


def load_features():
    return json.loads((PACKAGE / "data/features.json").read_text(encoding="utf-8"))


def module_constants():
    source = (PACKAGE / "index.mjs").read_text(encoding="utf-8")
    match = re.search(r'export const SKILL_DESCRIPTION =\s*((?:\s*"[^"]*"\s*\+?)+)', source)
    if not match:
        raise AssertionError("SKILL_DESCRIPTION not found in index.mjs")
    return "".join(re.findall(r'"([^"]*)"', match.group(1)))


def normalize(text):
    text = text.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"').replace("…", "...")
    return text.strip().strip("\"'").rstrip(".:;").strip()


def swift_labels(source):
    labels = set()
    for match in re.finditer(r'"((?:[^"\\\n]|\\.)*)"', source):
        raw = match.group(1)
        value = raw.replace('\\"', '"').replace("\\\\", "\\").replace("\\n", "\n").replace("\\t", "\t")
        labels.add(value)
        template = raw.replace('\\"', '"').replace("\\\\", "\\")
        template = re.sub(r"\\\([^()]*(?:\([^()]*\)[^()]*)*\)", "\x00", template)
        if "\x00" in template:
            labels.add(template)
    return labels


def app_label_index(repo=REPO):
    labels = set()
    for relative in ("apple/OpenCodeKit/Sources", "apple/UnboundApp", "apple/DuetMacHost/Sources"):
        root = repo / relative
        if not root.exists():
            continue
        for path in root.rglob("*.swift"):
            labels |= swift_labels(path.read_text(encoding="utf-8", errors="ignore"))
    resources = repo / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
    for path in resources.rglob("*"):
        if not path.is_file() or path.suffix not in (".json", ".strings", ".stringsdict"):
            continue
        text = path.read_text(encoding="utf-8", errors="ignore")
        if path.suffix == ".json":
            try:
                def walk(value):
                    if isinstance(value, str):
                        labels.add(value)
                    elif isinstance(value, dict):
                        for key, item in value.items():
                            labels.add(key)
                            walk(item)
                    elif isinstance(value, list):
                        for item in value:
                            walk(item)
                walk(json.loads(text))
            except json.JSONDecodeError:
                pass
        else:
            for line in text.splitlines():
                if line.strip():
                    labels.add(line.strip())
    normed = {normalize(label) for label in labels if label.strip()}
    templates = []
    for label in labels:
        if "\x00" not in label:
            continue
        chunks = [normalize(part) for part in label.split("\x00")]
        if sum(len(part.strip()) for part in chunks) < 4 or all(len(part.strip()) < 2 for part in chunks):
            continue
        templates.append(re.compile("^" + ".+?".join(re.escape(part) for part in chunks) + "$"))
    return normed, templates


def label_pattern(label):
    text = normalize(label)
    out = []
    index = 0
    while index < len(text):
        if text.startswith("...", index):
            out.append(".+?")
            index += 3
            continue
        if text[index] == "[":
            end = text.find("]", index)
            if end != -1:
                out.append(".+?")
                index = end + 1
                continue
        if text.startswith("(...)", index):
            out.append(".+?")
            index += 5
            continue
        match = re.match(r"\b([NXY])\b", text[index:])
        if match:
            out.append(".+?")
            index += match.end()
            continue
        out.append(re.escape(text[index]))
        index += 1
    return re.compile("^" + "".join(out) + "$")


class HelpDatasetTests(unittest.TestCase):
    def setUp(self):
        self.dataset = load_features()
        self.features = self.dataset["features"]

    def test_has_48_stable_features_with_required_fields(self):
        sys.path.insert(0, str(PACKAGE))
        try:
            import generate
        finally:
            sys.path.pop(0)
        self.assertEqual(self.dataset["schema"], 1)
        self.assertEqual(len(self.features), 48)
        ids = [feature["id"] for feature in self.features]
        self.assertEqual(len(ids), len(set(ids)))
        labels = set(self.dataset["statusLabels"])
        for feature in self.features:
            with self.subTest(feature=feature["id"]):
                for key in generate.REQUIRED_FEATURE_KEYS:
                    self.assertIn(key, feature)
                self.assertTrue(feature["status"])
                self.assertTrue(set(feature["status"]) <= labels)
                self.assertTrue(feature["ask"])
                self.assertTrue(feature["steps"] and any(group["items"] for group in feature["steps"]))
                self.assertTrue(feature["summary"].strip())
                self.assertFalse(re.search(r"\*\*", feature["summary"]))
                short = feature["shortTitle"]
                self.assertTrue(short.strip())
                self.assertLessEqual(len(short), 40)
                self.assertFalse(short.endswith("."))
                self.assertNotIn("\n", short)
                self.assertTrue(feature["agent"]["check"])
                for link in feature["links"]:
                    self.assertTrue(link["url"].startswith("unbound://settings/"), link)
                    self.assertTrue(link["label"].strip())

    def test_routes_cover_every_link_and_are_unique(self):
        routes = self.dataset["routes"]
        slugs = [row["slug"] for row in routes]
        self.assertEqual(len(slugs), len(set(slugs)))
        known = {row["url"] for row in routes}
        for feature in self.features:
            for link in feature["links"]:
                with self.subTest(feature=feature["id"], url=link["url"]):
                    self.assertIn(link["url"], known)
        self.assertIn("unbound://settings/notifications", known)

    def test_project_checks_use_and_verify_the_native_location(self):
        for feature in self.features:
            with self.subTest(feature=feature["id"]):
                check = feature["agent"]["check"]
                self.assertNotIn("?directory=", check)
                if "location[directory]" in check:
                    self.assertIn("location.directory", check)
        recap = next(feature for feature in self.features if feature["id"] == "recap")
        setup = " ".join(item for group in recap["steps"] for item in group["items"])
        self.assertIn("unbound://settings/connections/recap", [link["url"] for link in recap["links"]])
        self.assertIn("your own Recap server", setup)
        self.assertIn("https://", setup)

    def test_generated_skill_matches_dataset_and_manifest(self):
        files = GENERATE["generate"](self.dataset)
        self.assertEqual(files["SKILL.md"], (SKILL_DIR / "SKILL.md").read_text(encoding="utf-8"))
        self.assertEqual(files["manifest.json"], (SKILL_DIR / "manifest.json").read_text(encoding="utf-8"))
        manifest = json.loads(files["manifest.json"])
        self.assertEqual(manifest["features"], 48)
        self.assertEqual(manifest["packageVersion"], json.loads((PACKAGE / "package.json").read_text())["version"])
        self.assertEqual(manifest["openCodeVersion"], self.dataset["openCodeVersion"])
        self.assertEqual(len(manifest["contentSha256"]), 64)
        references = {p.name for p in (SKILL_DIR / "references").glob("*.md")}
        expected = {f"{feature['id']}.md" for feature in self.features}
        self.assertEqual(references, expected)
        for feature in self.features:
            body = files[f"references/{feature['id']}.md"]
            self.assertTrue(body.startswith(f"# {feature['shortTitle']}"))
            self.assertIn("## Check that it worked", body)
            self.assertIn("## Agent notes", body)
        skill = files["SKILL.md"]
        for feature in self.features:
            self.assertIn(f"references/{feature['id']}.md", skill)
        self.assertIn("about this app itself", skill.lower())
        self.assertIn("here or in this app", skill.lower())
        self.assertIn("another device", skill.lower())
        self.assertIn("ordinary coding, research", skill.lower())
        self.assertEqual(module_constants(), GENERATE["SKILL_DESCRIPTION"])

    def test_app_resource_is_generated_copy_of_dataset(self):
        app_resource = REPO / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-help-features.json"
        self.assertTrue(app_resource.is_file())
        self.assertEqual(app_resource.read_bytes(), (PACKAGE / "data/features.json").read_bytes())

    def test_skill_does_not_leak_internal_details(self):
        texts = [json.dumps(self.dataset, ensure_ascii=False)]
        texts.append((SKILL_DIR / "SKILL.md").read_text(encoding="utf-8"))
        texts += [p.read_text(encoding="utf-8") for p in (SKILL_DIR / "references").glob("*.md")]
        patterns = [
            r"packages/", r"deploy/", r"docs/[a-z]", r"\.swift\b", r"\bbuild\s+(?:200|102)\b",
            r"private-repo", r"Public-copy", r"Personal Hub", r"/data/" + "state", r"/" + "Volumes/Development",
            r"\bOC[A-Z][A-Za-z]+\b",
        ]
        # The server guide's public commands may name the script they run.
        script = "deploy/opencode/first-server/setup.sh"
        self.assertTrue((REPO / script).is_file())
        for text in texts:
            text = text.replace(f"bash unbound/{script}", "").replace(f"bash {script} update-pinned", "")
            for pattern in patterns:
                with self.subTest(pattern=pattern):
                    self.assertIsNone(re.search(pattern, text), f"{pattern} leaked into help content")

    def test_every_bold_label_exists_in_the_app_source(self):
        normed, templates = app_label_index()
        self.assertGreater(len(normed), 5000, "App source labels were not found; check the sparse checkout")
        bold = set()
        for path in [SKILL_DIR / "SKILL.md", *(SKILL_DIR / "references").glob("*.md")]:
            bold |= set(re.findall(r"\*\*(.+?)\*\*", path.read_text(encoding="utf-8")))
        self.assertGreater(len(bold), 300)
        missing = []
        for label in sorted(bold):
            text = normalize(label)
            if not text or text in normed:
                continue
            pattern = label_pattern(text)
            if any(pattern.match(item) for item in normed) or any(pattern.match(text) for pattern in templates):
                continue
            missing.append(label)
        self.assertEqual(missing, [], f"Guide labels no longer exist in app source: {missing}")

    def test_package_manifest_lists_every_shipped_file(self):
        manifest = json.loads((PACKAGE / "package.json").read_text())
        files = manifest["files"]
        self.assertEqual(len(files), len(set(files)))
        expected = {
            "index.mjs", "data/features.json", "skills/unbound-help/SKILL.md", "skills/unbound-help/manifest.json",
            "README.md", "LICENSE", *[f"skills/unbound-help/references/{f['id']}.md" for f in self.features],
        }
        self.assertEqual(set(files), expected)
        for name in files:
            self.assertTrue((PACKAGE / name).is_file(), name)
        self.assertEqual(manifest["name"], "@unbound/opencode-help")
        self.assertEqual(manifest["version"], "0.1.18")
        self.assertEqual(manifest["license"], "AGPL-3.0-only")
        for internal in ("generate.py", "pack.py", "test_help_package.py", "test_stock_opencode_2_7_0.py"):
            self.assertNotIn(internal, files)

    def test_catalogued_archive_contains_only_the_help_skill(self):
        import tarfile

        resources = REPO / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
        catalog = json.loads((resources / "stock-plugins.json").read_text(encoding="utf-8"))
        help_plugin = next(item for item in catalog if item["id"] == "unbound.help")
        archive_path = resources / f"unbound-opencode-help-{help_plugin['version']}.tgz"
        self.assertEqual(hashlib.sha256(archive_path.read_bytes()).hexdigest(), help_plugin["bundleSHA256"])
        with tarfile.open(archive_path, "r:gz") as archive:
            self.assertEqual(
                [member.name for member in archive.getmembers() if pathlib.PurePosixPath(member.name).name == "SKILL.md"],
                ["package/skills/unbound-help/SKILL.md"],
            )

    def test_tarball_is_deterministic_and_matches_package_files(self):
        with tempfile.TemporaryDirectory(prefix="help-pack.") as directory:
            root = pathlib.Path(directory)
            first = PACK["build_and_verify_tarball"](PACKAGE, root / "one.tgz")
            second = PACK["build_and_verify_tarball"](PACKAGE, root / "two.tgz")
            self.assertEqual(first, second)
            self.assertEqual((root / "one.tgz").read_bytes(), (root / "two.tgz").read_bytes())
            integrity = PACK["build_and_verify_tarball"].__globals__["base64"].b64encode(
                hashlib.sha512((root / "one.tgz").read_bytes()).digest()
            ).decode()
            self.assertEqual(first, integrity)
            import tarfile
            with tarfile.open(root / "one.tgz", "r:gz") as archive:
                members = archive.getmembers()
                expected = {f"package/{name}" for name in PACK["PACKAGE_FILES"]}
                self.assertEqual({member.name for member in members}, expected)
                for member in members:
                    self.assertTrue(member.isfile())
                    self.assertEqual(member.mode, 0o644)
                    self.assertEqual(member.mtime, 0)
                    self.assertEqual((member.uid, member.gid, member.uname, member.gname), (0, 0, "", ""))
                    self.assertEqual(
                        archive.extractfile(member).read(),
                        (PACKAGE / member.name.removeprefix("package/")).read_bytes(),
                    )


if __name__ == "__main__":
    unittest.main()
