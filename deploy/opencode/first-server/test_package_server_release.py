"""Package tests use scratch copies of the current pins and tiny fake archives."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
OPENSSL = "/usr/bin/openssl"
SCRIPT = HERE / "package_server_release.py"
SPEC = importlib.util.spec_from_file_location("package_server_release", SCRIPT)
packager = importlib.util.module_from_spec(SPEC)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class PackageReleaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        SPEC.loader.exec_module(packager)
        cls.release = packager.release

    def setUp(self):
        self.temporary = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.root = self.temporary / "repo"
        directory = self.root / "deploy/opencode/first-server"
        site = directory / "site/unbound"
        resources = self.root / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
        packages = site / "packages"
        for path in (packages, resources, self.root / "apple/OpenCodeKit/Sources/OpenCodeKit"):
            path.mkdir(parents=True, exist_ok=True)
        for name in ("package_server_release.py", "server_release.py"):
            shutil.copyfile(HERE / name, directory / name)
        setup_source = HERE / "setup.sh"
        setup_text = setup_source.read_text("utf-8")
        shutil.copyfile(setup_source, directory / "setup.sh")

        self.archives = self.temporary / "archives"
        self.archives.mkdir()
        self.engine = {
            "x86_64": b"fake small x86-64 OpenCode archive\n",
            "aarch64": b"fake small arm64 OpenCode archive\n",
        }
        for arch, name in self.release.ARCHIVES.items():
            (self.archives / name).write_bytes(self.engine[arch])

        matches = list(re.finditer(r"(?m)^([ \t]*checksum=)([0-9a-f]{64})([ \t]*;;)", setup_text))
        self.assertEqual(len(matches), 2, "installer platform checksum layout changed")
        patched = setup_text
        for match, arch in reversed(list(zip(matches, ("x86_64", "aarch64")))):
            patched = patched[:match.start(2)] + digest(self.engine[arch]) + patched[match.end(2):]
        (directory / "setup.sh").write_text(patched, encoding="utf-8")
        (site / "setup").write_text(patched, encoding="utf-8")

        for source in (HERE / "site/unbound/packages").iterdir():
            if source.is_file():
                shutil.copyfile(source, packages / source.name)
        for name in ("stock-plugins.json", "new-workspace-instructions.md", "new-workspace-permissions.json"):
            shutil.copyfile(REPO / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources" / name, resources / name)
        for source in (REPO / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources").glob("unbound-opencode-*.tgz"):
            shutil.copyfile(source, resources / source.name)
        shutil.copyfile(REPO / "apple/OpenCodeKit/Sources/OpenCodeKit/OCNewWorkspace.swift",
                        self.root / "apple/OpenCodeKit/Sources/OpenCodeKit/OCNewWorkspace.swift")
        self.pins = packager.load_source(self.root)
        self.keys = self.temporary / "keys"
        self.keys.mkdir()
        self.signing_key, self.signing_public = self.new_key("signing")

    def new_key(self, name):
        private = self.keys / f"{name}.pem"
        public = self.keys / f"{name}.pub.pem"
        subprocess.run([OPENSSL, "genpkey", "-algorithm", "Ed25519", "-out", str(private)],
                       check=True, capture_output=True)
        subprocess.run([OPENSSL, "pkey", "-in", str(private), "-pubout", "-out", str(public)],
                       check=True, capture_output=True)
        return private, public

    def raw_public(self, public):
        der = subprocess.run([OPENSSL, "pkey", "-pubin", "-in", str(public), "-outform", "DER"],
                             check=True, capture_output=True).stdout
        self.assertEqual(der[:12].hex(), "302a300506032b6570032100")
        return base64.b64encode(der[-32:]).decode("ascii")

    def transition(self, signer, successor_public, generation):
        raw = self.raw_public(successor_public)
        message = self.temporary / f"transition-{generation}"
        proof = self.temporary / f"transition-{generation}.sig"
        message.write_text(f"Unbound server release key {generation}\n{raw}\n", encoding="ascii")
        subprocess.run([OPENSSL, "pkeyutl", "-sign", "-inkey", str(signer), "-rawin",
                        "-in", str(message), "-out", str(proof)], check=True, capture_output=True)
        return {"key": raw, "signature": base64.b64encode(proof.read_bytes()).decode("ascii")}

    def command(self, output, key, notes=("Fixes a startup error.",), sequence=7,
                app_version="0.1.0", security_flag="--security-update", extra=()):
        result = [
            sys.executable, "-IB", str(self.root / "deploy/opencode/first-server/package_server_release.py"),
            "--sequence", str(sequence), "--app-version", app_version,
            *[item for note in notes for item in ("--notes", note)], security_flag,
            "--opencode-archives", str(self.archives), "--output", str(output),
            "--signing-key", str(key),
        ]
        result.extend(str(value) for value in extra)
        return subprocess.run(result, capture_output=True, text=True)

    def checksum(self, path):
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def test_cli_stages_manifest_assets_and_signature_without_private_key_or_logs(self):
        output = self.temporary / "release"
        key_before = self.checksum(self.signing_key)
        result = self.command(output, self.signing_key)
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(summary["release_tag"], "server-v7")
        self.assertEqual(summary["index_tag"], "server-stable")
        self.assertEqual(summary["index_assets"], ["server-release.json", "server-release.sig"])
        self.assertEqual(set(summary["release_assets"]), {
            "opencode-linux-x64.tar.gz", "opencode-linux-arm64.tar.gz",
            "new-workspace-instructions.md", "new-workspace-permissions.json",
            *{addon["name"] for addon in self.pins["addons"]},
        })
        expected = set(summary["release_assets"]) | {"server-release.json", "server-release.sig"}
        self.assertEqual({path.name for path in output.iterdir()}, expected)
        self.assertEqual(self.checksum(self.signing_key), key_before)
        for path in output.iterdir():
            self.assertFalse(path.is_symlink())
            self.assertFalse(path.name.endswith(".pem") or path.name.endswith(".log"))

        manifest = output / "server-release.json"
        signature = output / "server-release.sig"
        data = self.release.read_verified(manifest, signature, self.signing_public)
        self.assertEqual(data["schema"], 1)
        self.assertEqual(data["sequence"], 7)
        self.assertEqual(data["app_version"], "0.1.0")
        self.assertTrue(data["security_update"])
        self.assertEqual(data["notes"], ["Fixes a startup error."])
        self.assertEqual(data["engine"], self.pins["engine"])
        self.assertEqual(data["addons"], self.pins["addons"])
        self.assertEqual(data["instructions_sha256"], self.pins["instructions_sha256"])
        self.assertEqual(data["permissions_sha256"], self.pins["permissions_sha256"])
        self.assertNotIn("key_chain", data)
        self.assertEqual(len(signature.read_bytes()), 64)
        for arch, name in self.release.ARCHIVES.items():
            self.assertEqual((output / name).read_bytes(), self.engine[arch])
        self.assertEqual((output / "new-workspace-instructions.md").read_bytes(),
                         self.pins["files"]["new-workspace-instructions.md"].read_bytes())
        self.assertEqual((output / "new-workspace-permissions.json").read_bytes(),
                         self.pins["files"]["new-workspace-permissions.json"].read_bytes())
        for addon in self.pins["addons"]:
            self.assertEqual((output / addon["name"]).read_bytes(),
                             self.pins["files"][addon["name"]].read_bytes())

    def test_non_security_release_flag_is_recorded(self):
        output = self.temporary / "ordinary"
        result = self.command(output, self.signing_key, security_flag="--no-security-update",
                              notes=("First note.", "Second note."))
        self.assertEqual(result.returncode, 0, result.stderr)
        data = self.release.read_verified(output / "server-release.json",
                                          output / "server-release.sig", self.signing_public)
        self.assertFalse(data["security_update"])
        self.assertEqual(data["notes"], ["First note.", "Second note."])

    def test_rotation_chain_verifies_through_original_root_before_finalizing(self):
        root_key, root_public = self.new_key("root")
        child_key, child_public = self.new_key("child")
        leaf_key, leaf_public = self.new_key("leaf")
        chain = [
            self.transition(root_key, child_public, 2),
            self.transition(child_key, leaf_public, 3),
        ]
        chain_file = self.temporary / "chain.json"
        chain_file.write_text(json.dumps(chain), encoding="utf-8")
        output = self.temporary / "rotation"
        result = self.command(output, leaf_key, extra=(
            "--key-chain", chain_file, "--root-public-key", root_public,
        ))
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = output / "server-release.json"
        signature = output / "server-release.sig"
        data = json.loads(manifest.read_text("utf-8"))
        self.assertEqual(data["key_chain"], chain)
        self.release.read_verified(manifest, signature, root_public, 3)
        names = {path.name for path in output.iterdir()}
        self.assertNotIn("transition", names)
        self.assertFalse(any(name.startswith("key-") for name in names))

    def test_chain_requires_original_root_and_rejects_wrong_or_tampered_chain(self):
        root_key, root_public = self.new_key("root")
        child_key, child_public = self.new_key("child")
        leaf_key, leaf_public = self.new_key("leaf")
        _, other_public = self.new_key("other")
        chain = [
            self.transition(root_key, child_public, 2),
            self.transition(child_key, leaf_public, 3),
        ]
        chain_file = self.temporary / "chain.json"
        chain_file.write_text(json.dumps(chain), encoding="utf-8")

        output = self.temporary / "no-root"
        result = self.command(output, leaf_key, extra=("--key-chain", chain_file))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("root-public-key", result.stderr)
        self.assertFalse(output.exists())

        output = self.temporary / "wrong-root"
        result = self.command(output, leaf_key, extra=(
            "--key-chain", chain_file, "--root-public-key", other_public,
        ))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output.exists())
        self.assertEqual([path.name for path in self.temporary.iterdir()
                          if path.name.startswith(f".{output.name}.")], [])

        broken = [dict(chain[0]), dict(chain[1])]
        broken[1]["signature"] = base64.b64encode(b"\0" * 64).decode("ascii")
        chain_file.write_text(json.dumps(broken), encoding="utf-8")
        output = self.temporary / "broken-chain"
        result = self.command(output, leaf_key, extra=(
            "--key-chain", chain_file, "--root-public-key", root_public,
        ))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output.exists())

    def test_root_public_key_without_chain_is_rejected(self):
        _, root_public = self.new_key("root")
        output = self.temporary / "root-only"
        result = self.command(output, self.signing_key, extra=("--root-public-key", root_public))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("key-chain", result.stderr)
        self.assertFalse(output.exists())

    def test_changed_staged_resource_or_engine_archive_prevents_final_output(self):
        resource = self.root / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources" / self.pins["addons"][0]["name"]
        original = resource.read_bytes()
        resource.write_bytes(original + b"x")
        output = self.temporary / "bad-resource"
        with self.assertRaises(packager.PackagingError):
            packager.package_release(7, "0.1.0", ["Fixes a startup error."], True, self.archives,
                                     output, self.signing_key, root=self.root)
        self.assertFalse(output.exists())
        self.assertEqual([path.name for path in self.temporary.iterdir()
                          if path.name.startswith(f".{output.name}.")], [])

        resource.write_bytes(original)
        other = self.temporary / "bad-engine"
        engine = self.archives / self.release.ARCHIVES["aarch64"]
        engine.write_bytes(engine.read_bytes() + b"x")
        with self.assertRaisesRegex(packager.PackagingError, "OpenCode archive"):
            packager.package_release(7, "0.1.0", ["Fixes a startup error."], True, self.archives,
                                     other, self.signing_key, root=self.root)
        self.assertFalse(other.exists())

    def test_app_version_needs_three_numeric_components(self):
        for version in ("0.1", "1", "0.1.0.1", "v0.1.0", "0.01.0"):
            with self.subTest(version=version):
                output = self.temporary / ("bad-" + version.replace(".", "-"))
                with self.assertRaisesRegex(packager.PackagingError, "three numeric components"):
                    packager.package_release(7, version, ["Fixes a startup error."], True, self.archives,
                                             output, self.signing_key, root=self.root)
                self.assertFalse(output.exists())
        result = self.command(self.temporary / "bad-cli", self.signing_key, app_version="0.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("three numeric components", result.stderr)

    def test_canonical_root_rejects_ephemeral_key_and_accepts_matching_root_or_chain(self):
        root_key, root_public = self.new_key("canonical")
        canonical = self.root / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-server-release-key.pem"
        shutil.copyfile(root_public, canonical)
        output = self.temporary / "ephemeral"
        result = self.command(output, self.signing_key)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("shipped server release root key", result.stderr)
        self.assertFalse(output.exists())

        output = self.temporary / "canonical-direct"
        result = self.command(output, root_key)
        self.assertEqual(result.returncode, 0, result.stderr)
        data = self.release.read_verified(output / "server-release.json",
                                          output / "server-release.sig", root_public)
        self.assertNotIn("key_chain", data)

        child_key, child_public = self.new_key("canonical-child")
        chain = [self.transition(root_key, child_public, 2)]
        chain_file = self.temporary / "canonical-chain.json"
        chain_file.write_text(json.dumps(chain), encoding="utf-8")
        output = self.temporary / "canonical-chain"
        result = self.command(output, child_key, extra=("--key-chain", chain_file))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.release.read_verified(output / "server-release.json",
                                   output / "server-release.sig", root_public, 2)

        output = self.temporary / "canonical-wrong-root"
        result = self.command(output, child_key, extra=(
            "--key-chain", chain_file, "--root-public-key", self.signing_public,
        ))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("shipped root key", result.stderr)
        self.assertFalse(output.exists())

    def test_openssl_override_and_discovery_reject_non_openssl_3(self):
        self.assertTrue(packager.openssl3(packager.resolve_openssl({})))
        fake = self.temporary / "openssl-libre"
        fake.write_text("#!/bin/sh\nprintf 'LibreSSL 3.3.6\\n'\n", encoding="ascii")
        fake.chmod(0o755)
        self.assertFalse(packager.openssl3(fake))
        with self.assertRaisesRegex(packager.PackagingError, "UNBOUND_OPENSSL"):
            packager.resolve_openssl({"UNBOUND_OPENSSL": str(fake)})
        with self.assertRaisesRegex(packager.PackagingError, "UNBOUND_OPENSSL"):
            packager.resolve_openssl({"UNBOUND_OPENSSL": "/nonexistent/openssl"})
        selected = packager.resolve_openssl({"UNBOUND_OPENSSL": "/usr/bin/openssl"})
        self.assertEqual(selected, "/usr/bin/openssl")

    def test_existing_output_directory_is_not_changed(self):
        output = self.temporary / "existing"
        output.mkdir()
        sentinel = output / "keep.txt"
        sentinel.write_text("keep", encoding="utf-8")
        with self.assertRaisesRegex(packager.PackagingError, "must not exist"):
            packager.package_release(7, "0.1.0", ["Fixes a startup error."], True, self.archives,
                                     output, self.signing_key, root=self.root)
        self.assertEqual(sentinel.read_text("utf-8"), "keep")
        self.assertEqual({path.name for path in output.iterdir()}, {"keep.txt"})


if __name__ == "__main__":
    unittest.main()
