import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import checkpoints


class CheckpointTests(unittest.TestCase):
    def setUp(self):
        self.env = dict(GITHUB_RUN_ID="7", GITHUB_SHA="commit", GITHUB_REF="refs/heads/master",
                        GITHUB_REPOSITORY="owner/repo")
        self.run = dict(id=6, status="completed", head_sha="commit", head_branch="master",
                        head_repository=dict(full_name="owner/repo"), event="schedule",
                        path=".github/workflows/build_notarized_release.yaml")
        self.entry = dict(directory="variant", artifact="expected", dmg="qbittorrent.dmg")
        self.artifact = dict(name="expected", id=15, expired=False, digest="sha256:abc")

    @patch.object(checkpoints, "api")
    def test_only_trusted_releases_at_same_revision(self, api):
        runs = [self.run, dict(self.run, id=5, event="pull_request"),
                dict(self.run, id=4, head_repository=dict(full_name="fork/repo")),
                dict(self.run, id=3, head_sha="other"), dict(self.run, id=2, path="other"),
                dict(self.run, id=1, head_branch="other")]
        api.return_value = json.dumps(dict(workflow_runs=runs))
        self.assertEqual(list(checkpoints.candidates(self.env)), [7, 6])
        self.assertEqual(list(checkpoints.candidates(dict(self.env, FORCE_REBUILD="true"))), [7])

    @patch.object(checkpoints, "api")
    def test_resume_incomplete_matrix_from_multiple_runs(self, api):
        other = dict(self.entry, artifact="another")
        api.side_effect = [
            json.dumps(dict(artifacts=[self.artifact, dict(self.artifact, name="another", expired=True)],
                            total_count=2)),
            json.dumps(dict(workflow_runs=[self.run])),
            json.dumps(dict(artifacts=[dict(self.artifact, name="another", id=16)], total_count=1))]
        result = checkpoints.find([self.entry, other], self.env)
        self.assertEqual({key: a["id"] for key, a in result.items()}, {"expected": 15, "another": 16})

    @patch.object(checkpoints, "api")
    def test_verify_only_complete_and_unchanged_packages(self, api):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaisesRegex(ValueError, "Missing"):
                checkpoints.collect([self.entry], {}, root / "empty")
            found = {"expected": self.artifact}
            api.return_value = b"changed"
            with self.assertRaisesRegex(ValueError, "digest"):
                checkpoints.collect([self.entry], found, root / "bad")
            for name in ("../wrong.dmg", "qbittorrent.dmg"):
                stream = io.BytesIO()
                with zipfile.ZipFile(stream, "w") as archive:
                    archive.writestr(name, b"content")
                api.return_value = stream.getvalue()
                self.artifact["digest"] = "sha256:" + hashlib.sha256(api.return_value).hexdigest()
                if name.startswith(".."):
                    with self.assertRaisesRegex(ValueError, "Unexpected"):
                        checkpoints.collect([self.entry], found, root / "unsafe")
                else:
                    checkpoints.collect([self.entry], found, root / "valid")
                    self.assertEqual((root / "valid" / "variant" / name).read_bytes(), b"content")


if __name__ == "__main__":
    unittest.main()
