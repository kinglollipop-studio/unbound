"""Unit tests for with_texts.py plugin rewriting and thread-safe folder setup."""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import with_texts

CANDIDATE_INDEX = """const coordinator = `## Running the project
Candidate coordinator instructions.`;

const worker = `## Executing the assignment
Candidate worker instructions.`;
"""

class QuietTextTest(unittest.TestCase):
    def test_production_quiet_replay_uses_literal_token(self):
        with mock.patch.dict("os.environ", {"QUIET": "1"}):
            replay = with_texts.build_plugin(HERE / "index.mjs", HERE / "unused.log")
        self.assertNotIn("${QUIET_REPLY}", replay)
        self.assertIn("<quiet>No update.</quiet>", replay)

CANDIDATE_BASE = """export const OWN = {
  coordinator: `# Who you are

Candidate coordinator persona.`,
  worker: `# Who you are

Candidate worker persona.`,
};
export function editBase(system, role, mode = "edits") {
  if (mode === "own" && system[0]?.text?.includes("# Harness\\n")) {
    system[0] = { ...system[0], text: `Intro\\n\\n# Harness\\n- tool\\n\\n${OWN[role]}` };
  }
}
"""

RUNNER = """
import serverPlugin from %s;
import candidatePlugin from %s;

const cases = JSON.parse(process.argv[1]);
const out = [];
for (const c of cases) {
  const hooks = [];
  const session = c.child ? { id: "s", parentID: "root" } : { id: "s" };
  await serverPlugin.setup({
    options: { base: c.serverBase, updates: { enabled: false }, dialogue: false, places: false, approvals: false, memory: false, senders: false, projects: false, repositories: false, pictures: false, finish: false },
    session: { get: async () => session, hook: async (name, fn) => { if (name === "context") hooks.push(fn); } },
  });
  await candidatePlugin.setup({
    session: { hook: async (name, fn) => { if (name === "context") hooks.push(fn); } },
  });
  const event = { sessionID: "s", system: c.system, options: c.options };
  for (const fn of hooks) await fn(event);
  out.push(event);
}
console.log(JSON.stringify(out));
"""


class WithTextsTests(unittest.TestCase):
    def setUp(self):
        self.scratch = Path(tempfile.mkdtemp(prefix="with-texts-test-"))
        self.addCleanup(shutil.rmtree, self.scratch, True)
        self.candidate = self.scratch / "candidate"
        self.candidate.mkdir()
        (self.candidate / "index.mjs").write_text(CANDIDATE_INDEX)
        (self.candidate / "base.mjs").write_text(CANDIDATE_BASE)
        self.seen = self.scratch / "seen.log"

    def run_cases(self, base, cases):
        plugin = with_texts.build_plugin(self.candidate / "index.mjs", self.seen, base=base)
        place = with_texts.write_plugin(plugin)
        self.addCleanup(shutil.rmtree, place.parent, True)
        script = RUNNER % (json.dumps((HERE / "index.mjs").as_uri()), json.dumps(place.as_uri()))
        result = subprocess.run(
            ["node", "--input-type=module", "-e", script, json.dumps(cases)],
            capture_output=True, text=True, check=True,
        )
        return json.loads(result.stdout)

    def test_claude_code_instructions_replaces_own_without_duplicating_or_touching_explore(self):
        results = self.run_cases("own", [
            {"child": False, "serverBase": "own", "system": [], "options": {"claudeCodeInstructions": "Folder rules"}},
            {"child": True, "serverBase": "own", "system": [], "options": {"claudeCodeInstructions": ""}},
            {"child": True, "serverBase": "own", "system": [{"type": "text", "text": "You search files."}], "options": {"claudeCodeInstructions": "Folder rules"}},
            {"child": False, "serverBase": False, "system": [], "options": {"claudeCodeInstructions": "Folder rules"}},
            {"child": False, "serverBase": "own", "system": [{"type": "text", "text": "Prompt\n\n# Harness\n- tool\n\n# Personality\nStock."}], "options": {"claudeCodeInstructions": "Folder rules"}},
        ])
        coord, worker_empty, explore, no_server_base, harnessed = [r["options"]["claudeCodeInstructions"] for r in results]

        self.assertEqual(coord.count("# Who you are\n"), 1)
        self.assertTrue(coord.startswith("Folder rules\n\n# Who you are\n\nCandidate coordinator persona.\n\n## Running the project\nCandidate coordinator instructions."))
        self.assertNotIn("colleague the owner likes", coord)

        self.assertEqual(worker_empty.count("# Who you are\n"), 1)
        self.assertTrue(worker_empty.startswith("# Who you are\n\nCandidate worker persona.\n\n## Executing the assignment\nCandidate worker instructions."))

        self.assertNotIn("# Who you are", explore)
        self.assertEqual(explore, "Folder rules\n\n## Executing the assignment\nCandidate worker instructions.")

        self.assertEqual(no_server_base.count("# Who you are\n"), 1)
        self.assertIn("Candidate coordinator persona.", no_server_base)

        self.assertEqual(harnessed.count("# Who you are\n"), 1)
        self.assertIn("Candidate coordinator persona.", harnessed)

    def test_base_edits_strips_server_own_and_empty_base_keeps_server_own(self):
        [edits] = self.run_cases("edits", [
            {"child": False, "serverBase": "own", "system": [], "options": {"claudeCodeInstructions": "Folder rules"}},
        ])
        self.assertEqual(
            edits["options"]["claudeCodeInstructions"],
            "Folder rules\n\n## Running the project\nCandidate coordinator instructions.",
        )

        [plain] = self.run_cases("", [
            {"child": False, "serverBase": "own", "system": [], "options": {"claudeCodeInstructions": "Folder rules"}},
        ])
        text = plain["options"]["claudeCodeInstructions"]
        self.assertEqual(text.count("# Who you are\n"), 1)
        self.assertIn("colleague the owner likes", text)
        self.assertTrue(text.endswith("## Running the project\nCandidate coordinator instructions."))

    def test_write_plugin_and_concurrent_prepare_are_race_free(self):
        plugin = with_texts.build_plugin(self.candidate / "index.mjs", self.seen, base="own")
        place = with_texts.write_plugin(plugin)
        self.addCleanup(shutil.rmtree, place.parent, True)
        self.assertEqual(place.read_text(), plugin)
        pkg = json.loads(place.with_name("package.json").read_text())
        self.assertEqual(pkg["main"], "index.mjs")

        folders = [self.scratch / f"proj-{n}" for n in range(8)]
        for folder in folders:
            folder.mkdir()
        shared_folder = self.scratch / "shared"
        shared_folder.mkdir()

        git_calls = []

        def fake_run(cmd, **kwargs):
            git_calls.append(cmd)
            time.sleep(0.01)
            return subprocess.CompletedProcess(cmd, 1, "", "")

        saved_place, saved_prepared = with_texts.PLACE, with_texts.prepared
        with_texts.PLACE = place
        with_texts.prepared = set()
        try:
            with mock.patch.object(with_texts.subprocess, "run", side_effect=fake_run):
                with ThreadPoolExecutor(max_workers=8) as pool:
                    list(pool.map(with_texts.prepare, folders))
                for folder in folders:
                    config = json.loads((folder / "opencode.json").read_text())
                    self.assertEqual(config["plugins"], [{"package": place.parent.as_uri()}])

                git_calls.clear()
                seen_ready = []

                def prepare_shared(_):
                    with_texts.prepare(shared_folder)
                    seen_ready.append((shared_folder / "opencode.json").exists())

                with ThreadPoolExecutor(max_workers=8) as pool:
                    list(pool.map(prepare_shared, range(8)))
                self.assertTrue(all(seen_ready))
                self.assertEqual(len(git_calls), 1)
                config = json.loads((shared_folder / "opencode.json").read_text())
                self.assertEqual(config["plugins"], [{"package": place.parent.as_uri()}])
        finally:
            with_texts.PLACE = saved_place
            with_texts.prepared = saved_prepared


if __name__ == "__main__":
    unittest.main()
