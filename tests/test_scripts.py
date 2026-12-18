"""Offline tests of the shell scripts. No compiler, registry or cloud requests."""

import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
IMAGE_ID = "sha256:" + "7" * 64


class Scripts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.root = self.base / "rattle"
        self.root.mkdir()
        for folder in ["scripts", "example"]:
            shutil.copytree(ROOT / folder, self.root / folder)
        for name in ["Dockerfile", ".dockerignore"]:
            shutil.copy(ROOT / name, self.root / name)
        self.src = self.root / "example/src/main.rt"
        self.before = self.src.read_bytes()
        self.receipt = self.root / "artifacts/verified-image"
        self.receipt.parent.mkdir()
        self.bin = self.base / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                        RATTLE_HOME=str(self.base), IMAGE_ID=IMAGE_ID)
        self.stub("bazel", r"""
case "$*" in
    *"--define=checked=off"*) ;;
    *) exit 22 ;;
esac
for arg; do
    case $arg in --script_path=*) output=${arg#*=} ;; esac
done
if [[ $2 == run ]]; then
    if [[ ${!#} == //tests/programs/cat ]]; then
        echo cat > "$output"
    else
        echo "echo ${EXPECTED_OUTPUT:-42}" > "$output"
    fi
    exit 0
fi
grep -Fq 'ensures { result ≡ value + 2 }' example/src/main.rt
case "$MODE" in
    accept) exit 0 ;;
    error) echo 'Network unavailable' ;;
    wrong) echo "\`other\` has goals that its tactic doesn't prove" ;;
    *) echo "\`successor\` has goals that its tactic doesn't prove" ;;
esac
exit 1
""")

    def stub(self, name, body):
        path = self.bin / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body)
        path.chmod(0o755)

    def invoke(self, script, *args, **settings):
        return subprocess.run([str(self.root / "scripts" / script), *args],
                              cwd=self.root, env=dict(self.env, **settings),
                              text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def test_intended_rejection(self):
        result = self.invoke("check-toolchain", MODE="reject")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("PASS false successor", result.stdout)
        self.assertEqual(self.before, self.src.read_bytes())

    def test_false_acceptance_and_unrelated_failures_block_release(self):
        for mode in ["accept", "error", "wrong"]:
            with self.subTest(mode=mode):
                result = self.invoke("check-toolchain", MODE=mode)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(self.before, self.src.read_bytes())

    def test_wrong_output(self):
        result = self.invoke("check-toolchain", MODE="reject", EXPECTED_OUTPUT="43")
        self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_private_files_do_not_enter_startup_payload(self):
        (self.root / ".env").write_text("unrelated")
        (self.root / "example/untracked").touch()
        (self.root / "scripts/untracked").touch()
        self.receipt.write_text(IMAGE_ID)
        result = self.invoke("package-source")
        self.assertEqual(result.returncode, 0, result.stdout)
        with tarfile.open(self.root / "artifacts/source.tgz") as packed:
            self.assertEqual(set(packed.getnames()), {
                "REVISION", ".dockerignore", "Dockerfile", "scripts/build",
                "scripts/check-toolchain", "scripts/check-antt", "scripts/verify", "example/BUILD.bazel",
                "example/proofs/Lib.antt", "example/src/main.rt",
            })

    def test_no_implicit_cloud_project(self):
        self.stub("gcloud", "touch gcloud-called")
        for args in [("start",), ("start", "--x"), ("destroy", "new-project")]:
            self.assertNotEqual(self.invoke("cloud", *args).returncode, 0)
        (self.root / "artifacts/cloud-project").write_text("original-project")
        self.assertNotEqual(self.invoke("cloud", "start", "new-project").returncode, 0)
        self.assertFalse((self.root / "gcloud-called").exists())

    def test_cloud_start_scopes_calls_to_requested_project(self):
        self.stub("gcloud", """
[[ $1 == --project=example-personal ]]
echo "$*" >> gcloud-called
case "$2" in
    projects) echo example-personal ;;
    auth) echo temporary-test-value ;;
esac
""")
        self.stub("terraform", """
[[ $1 == -chdir=infra && $TF_VAR_project_id == example-personal ]]
echo "$2" >> terraform-called
case "$2" in
    plan|apply) [[ $GOOGLE_OAUTH_ACCESS_TOKEN == temporary-test-value ]] ;;
esac
""")
        result = self.invoke("cloud", "start", "example-personal")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.root / "terraform-called").read_text().splitlines(),
                         ["init", "validate", "state", "plan", "apply"])
        self.assertNotIn("temporary-test-value", result.stdout)
        self.assertEqual((self.root / "artifacts/cloud-project").read_text().strip(),
                         "example-personal")

    def test_failed_terraform_validation_never_contacts_google(self):
        self.stub("terraform", '[[ "$2" != validate ]]')
        self.stub("gcloud", "touch gcloud-called")
        result = self.invoke("cloud", "start", "example-personal")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "gcloud-called").exists())

    def test_failed_recheck_invalidates_previous_receipt(self):
        self.receipt.write_text(IMAGE_ID)
        self.stub("docker", 'echo "$IMAGE_ID"')
        self.stub("git", "exit 1")
        result = self.invoke("verify")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.receipt.exists())

    def test_publish_fails_closed(self):
        self.stub("docker", 'touch docker-called')
        for receipt in [None, "", "sha256:123", "rattle-candidate:0.1"]:
            if receipt is not None:
                self.receipt.write_text(receipt)
            self.assertNotEqual(self.invoke("publish").returncode, 0)
        self.assertFalse((self.root / "docker-called").exists())

    def test_push_and_repull_by_digest(self):
        self.receipt.write_text(IMAGE_ID)
        self.stub("docker", r"""
echo "$*" >> docker.log
case $1 in
    image) echo "$IMAGE_ID" ;;
    push) echo "0.1: digest: $IMAGE_ID size: 42" ;;
esac
""")
        result = self.invoke("publish")
        self.assertEqual(result.returncode, 0, result.stdout)
        log = (self.root / "docker.log").read_text()
        self.assertIn(f"tag {IMAGE_ID} ghcr.io/ngomes82/rattle-toolchain:0.1", log)
        self.assertIn(f"pull ghcr.io/ngomes82/rattle-toolchain@{IMAGE_ID}", log)


if __name__ == "__main__":
    unittest.main()
