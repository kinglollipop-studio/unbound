"""The release key creator and release signer use real temporary test keys."""
import base64
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
CREATE = HERE / "create-server-release-key.sh"
SIGN = HERE / "sign-server-release.sh"
ED25519_DER_PREFIX = bytes.fromhex("302a300506032b6570032100")
LIVE_KEYS = []


def find_openssl():
    candidates = [
        os.environ.get("UNBOUND_OPENSSL"),
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/opt/openssl@3/bin/openssl",
        shutil.which("openssl"),
        "/usr/bin/openssl",
    ]
    for candidate in candidates:
        if not candidate or not os.access(candidate, os.X_OK):
            continue
        result = subprocess.run([candidate, "version"], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        version = result.stdout.strip()
        if result.returncode or not version.startswith("OpenSSL "):
            continue
        major = version.split()[1].split(".")[0]
        if major.isdigit() and int(major) >= 3:
            return candidate
    return None


OPENSSL = find_openssl()


class SigningTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not OPENSSL:
            raise unittest.SkipTest("OpenSSL 3 is required for signing tests")

    def setUp(self):
        scratch = self.enterContext(tempfile.TemporaryDirectory())
        self.directory = Path(scratch)
        os.chmod(self.directory, 0o700)
        self.keys = self.directory / "keys"
        self.keys.mkdir(mode=0o700)
        self.env = os.environ.copy()
        self.env["UNBOUND_OPENSSL"] = OPENSSL
        self.env.pop("OPENSSL", None)

    def run_script(self, script, *arguments, env=None, check=True):
        result = subprocess.run(
            [str(script), *map(str, arguments)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=env or self.env, text=True,
        )
        if check and result.returncode:
            self.fail(f"{script.name} failed ({result.returncode}): {result.stderr}")
        return result

    def create_key(self, name="release.pem", *options):
        path = self.keys / name
        result = self.run_script(CREATE, *options, path)
        return path, result.stdout

    def public_pem(self, key):
        return subprocess.check_output(
            [OPENSSL, "pkey", "-in", str(key), "-pubout"],
            stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True,
        )

    def public_der(self, key_path):
        for arguments in (
            ["-in", str(key_path), "-pubout", "-outform", "DER"],
            ["-pubin", "-in", str(key_path), "-outform", "DER"],
        ):
            result = subprocess.run(
                [OPENSSL, "pkey", *arguments], stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            )
            if not result.returncode:
                return result.stdout
        raise AssertionError(f"could not read public key from {key_path}")

    def sign_existing(self, key, manifest, signature):
        subprocess.run(
            [OPENSSL, "pkeyutl", "-sign", "-inkey", str(key), "-rawin",
             "-in", str(manifest), "-out", str(signature)],
            stdin=subprocess.DEVNULL, check=True,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )

    def verify_existing(self, public_pem, message, signature):
        result = subprocess.run(
            [OPENSSL, "pkeyutl", "-verify", "-pubin", "-inkey", str(public_pem),
             "-rawin", "-in", str(message), "-sigfile", str(signature)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        return result.returncode == 0

    def test_create_prints_only_public_key_and_sets_private_mode(self):
        path, output = self.create_key("release.pem")
        self.assertTrue(output.startswith("-----BEGIN PUBLIC KEY-----\n"))
        self.assertNotIn("PRIVATE", output)
        self.assertEqual(output, self.public_pem(path))
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.keys.stat().st_mode), 0o700)
        self.assertEqual(sorted(p.name for p in self.keys.iterdir()), ["release.pem"])

    def test_create_raw_base64_matches_the_ed25519_key(self):
        path, output = self.create_key("release.pem", "--base64")
        der = self.public_der(path)
        self.assertTrue(der.startswith(ED25519_DER_PREFIX))
        self.assertEqual(len(der), 44)
        self.assertEqual(output, base64.b64encode(der[-32:]).decode() + "\n")
        self.assertEqual(len(output.strip()), 44)

    def test_create_both_outputs_pem_then_base64(self):
        path, output = self.create_key("release.pem", "--both")
        lines = output.splitlines()
        self.assertEqual(lines[0], "-----BEGIN PUBLIC KEY-----")
        self.assertEqual(lines[-2], "-----END PUBLIC KEY-----")
        self.assertEqual(lines[-1], base64.b64encode(self.public_der(path)[-32:]).decode())

    def test_create_refuses_overwrite_symlink_and_unsafe_locations(self):
        path, first = self.create_key("release.pem")
        original = path.read_bytes()
        second = self.run_script(CREATE, path, check=False)
        self.assertNotEqual(second.returncode, 0)
        self.assertIn("overwrite", second.stderr)
        self.assertEqual(path.read_bytes(), original)

        target = self.directory / "target.pem"
        target.write_text("leave me alone\n")
        link = self.keys / "link.pem"
        link.symlink_to(target)
        result = self.run_script(CREATE, link, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("overwrite", result.stderr)
        self.assertEqual(target.read_text(), "leave me alone\n")
        self.assertTrue(link.is_symlink())

        relative = self.run_script(CREATE, "relative.pem", check=False)
        self.assertNotEqual(relative.returncode, 0)
        self.assertIn("absolute", relative.stderr)

        shared = self.directory / "shared"
        shared.mkdir(mode=0o755)
        os.chmod(shared, 0o755)
        result = self.run_script(CREATE, shared / "release.pem", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("owner-only", result.stderr)
        self.assertEqual(list(shared.iterdir()), [])

        missing = self.directory / "missing" / "release.pem"
        result = self.run_script(CREATE, missing, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("directory", result.stderr)

        real_dir = self.directory / "real"
        real_dir.mkdir(mode=0o700)
        alias = self.directory / "alias"
        alias.symlink_to(real_dir)
        result = self.run_script(CREATE, alias / "release.pem", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertEqual(list(real_dir.iterdir()), [])

    def test_create_requires_openssl3_and_honours_explicit_path(self):
        bad = self.run_script(CREATE, "--openssl", "/bin/true",
                              self.keys / "release.pem", check=False)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("OpenSSL 3", bad.stderr)
        self.assertEqual(list(self.keys.iterdir()), [])

        env = self.env.copy()
        env["UNBOUND_OPENSSL"] = "/bin/true"
        bad = self.run_script(CREATE, self.keys / "release.pem", env=env, check=False)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("OpenSSL 3", bad.stderr)

        good = self.run_script(CREATE, "--openssl", OPENSSL, self.keys / "release.pem")
        self.assertTrue(good.stdout.startswith("-----BEGIN PUBLIC KEY-----"))

    def test_sign_staging_produces_exact_64_byte_ledger_signature(self):
        key, public = self.create_key()
        public_path = self.keys / "release.pub.pem"
        public_path.write_text(public)
        stage = self.directory / "stage"
        stage.mkdir()
        manifest = stage / "server-release.json"
        original = b'{"schema":1,"notes":["exact bytes\r\n"]}'
        manifest.write_bytes(original)

        result = self.run_script(SIGN, key, stage)
        self.assertEqual(result.stdout, "")
        signature = stage / "server-release.sig"
        self.assertEqual(signature.stat().st_size, 64)
        self.assertTrue(self.verify_existing(public_path, manifest, signature))
        self.assertEqual(manifest.read_bytes(), original)

        manifest.write_bytes(original + b" ")
        self.assertFalse(self.verify_existing(public_path, manifest, signature))
        manifest.write_bytes(original)

        other = self.directory / "explicit.sig"
        self.run_script(SIGN, key, manifest, other)
        self.assertEqual(other.read_bytes(), signature.read_bytes())

        missing = self.run_script(SIGN, key, self.directory / "missing", check=False)
        self.assertNotEqual(missing.returncode, 0)

    def test_sign_is_idempotent_and_does_not_overwrite_different_or_symlink(self):
        key, _ = self.create_key()
        stage = self.directory / "stage"
        stage.mkdir()
        manifest = stage / "server-release.json"
        manifest.write_bytes(b'{"schema":1}\n')
        signature = stage / "server-release.sig"

        self.run_script(SIGN, key, stage)
        first = signature.read_bytes()
        self.run_script(SIGN, key, stage)
        self.assertEqual(signature.read_bytes(), first)
        self.assertEqual(signature.stat().st_size, 64)

        signature.write_bytes(b"x" * 64)
        refused = self.run_script(SIGN, key, stage, check=False)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("overwrite", refused.stderr)
        self.assertEqual(signature.read_bytes(), b"x" * 64)

        self.run_script(SIGN, "--replace", key, stage)
        self.assertEqual(signature.read_bytes(), first)

        target = stage / "target.sig"
        target.write_bytes(b"do not touch")
        signature.unlink()
        signature.symlink_to(target)
        refused = self.run_script(SIGN, key, stage, check=False)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("symlink", refused.stderr)
        self.assertEqual(target.read_bytes(), b"do not touch")
        self.assertTrue(signature.is_symlink())

        self.run_script(SIGN, "--replace", key, stage)
        self.assertFalse(signature.is_symlink())
        self.assertEqual(signature.read_bytes(), first)
        self.assertEqual(target.read_bytes(), b"do not touch")

        overwrite_manifest = self.run_script(SIGN, "--replace", key, manifest, manifest, check=False)
        self.assertNotEqual(overwrite_manifest.returncode, 0)
        self.assertEqual(manifest.read_bytes(), b'{"schema":1}\n')

    def test_sign_requires_private_key_file_to_be_private(self):
        key, _ = self.create_key()
        os.chmod(key, 0o644)
        stage = self.directory / "stage"
        stage.mkdir()
        (stage / "server-release.json").write_bytes(b"{}")
        result = self.run_script(SIGN, key, stage, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("chmod 600", result.stderr)
        self.assertFalse((stage / "server-release.sig").exists())

    def test_rotate_prints_json_proof_over_exact_statement(self):
        old_key, old_public = self.create_key("old.pem")
        new_key, new_public = self.create_key("new.pem")
        old_public_path = self.keys / "old.pub.pem"
        new_public_path = self.keys / "new.pub.pem"
        old_public_path.write_text(old_public)
        new_public_path.write_text(new_public)

        for generation in ("2", "17"):
            result = self.run_script(SIGN, "rotate", old_key, generation, new_public_path)
            self.assertEqual(result.stderr, "")
            data = json.loads(result.stdout)
            self.assertEqual(set(data), {"key", "signature"})
            raw_key = base64.b64decode(data["key"], validate=True)
            signature = base64.b64decode(data["signature"], validate=True)
            self.assertEqual(len(raw_key), 32)
            self.assertEqual(len(signature), 64)
            self.assertEqual(raw_key, self.public_der(new_public_path)[-32:])

            proof = self.directory / "proof"
            proof.write_bytes(
                f"Unbound server release key {generation}\n".encode("ascii")
                + base64.b64encode(raw_key) + b"\n"
            )
            proof_sig = self.directory / "proof.sig"
            proof_sig.write_bytes(signature)
            self.assertTrue(self.verify_existing(old_public_path, proof, proof_sig))

            # The proof must not verify over a different generation or LF form.
            proof.write_bytes(
                f"Unbound server release key {generation}\r\n".encode("ascii")
                + base64.b64encode(raw_key) + b"\n"
            )
            self.assertFalse(self.verify_existing(old_public_path, proof, proof_sig))

        # A different successor key changes both fields and still verifies.
        other_key, other_public = self.create_key("other.pem")
        other_public_path = self.keys / "other.pub.pem"
        other_public_path.write_text(other_public)
        first = json.loads(self.run_script(SIGN, "rotate", old_key, "2", new_public_path).stdout)
        second = json.loads(self.run_script(SIGN, "rotate", old_key, "2", other_public_path).stdout)
        self.assertNotEqual(first["key"], second["key"])
        self.assertNotEqual(first["signature"], second["signature"])

    def test_rotate_rejects_bad_generation_and_bad_successor(self):
        key, public = self.create_key()
        public_path = self.keys / "release.pub.pem"
        public_path.write_text(public)
        for generation in ("0", "02", "-1", "2\n", "abc", "1234567890"):
            with self.subTest(generation=generation):
                result = self.run_script(SIGN, "rotate", key, generation, public_path, check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("generation", result.stderr)

        not_a_key = self.directory / "not-a-key.pem"
        not_a_key.write_text("not a public key\n")
        result = self.run_script(SIGN, "rotate", key, "2", not_a_key, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

        private_as_successor = self.keys / "private-as-successor.pem"
        private_as_successor.write_bytes(key.read_bytes())
        # The private key PEM is not a public key PEM; it must be refused or
        # accepted only if OpenSSL genuinely derives the same Ed25519 public key.
        result = self.run_script(SIGN, "rotate", key, "2", private_as_successor, check=False)
        if result.returncode == 0:
            data = json.loads(result.stdout)
            self.assertEqual(base64.b64decode(data["key"]), self.public_der(public_path)[-32:])

        link = self.directory / "public-link.pem"
        link.symlink_to(public_path)
        result = self.run_script(SIGN, "rotate", key, "2", link, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)

        bad_key = self.directory / "bad-private.pem"
        bad_key.write_text("not a private key\n")
        os.chmod(bad_key, 0o600)
        result = self.run_script(SIGN, "rotate", bad_key, "2", public_path, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
