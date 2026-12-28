"""Recover matching DMGs from this release workflow, never from PR workflows."""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import zipfile


def api(path):
    return subprocess.check_output(["gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/{path}"])


def candidates(env):
    current = int(env["GITHUB_RUN_ID"])
    yield current
    if env.get("FORCE_REBUILD") == "true" or env["GITHUB_REF"] != "refs/heads/master":
        return
    # The same release-tooling commit is required even when a workflow has
    # the same name. Do not accept artifacts from forks or pull requests.
    endpoint = ("workflows/build_notarized_release.yaml/runs?branch=master"
                f"&head_sha={env['GITHUB_SHA']}&per_page=30")
    for run in json.loads(api(endpoint))["workflow_runs"]:
        if (run["id"] < current and run["status"] == "completed"
                and run["head_branch"] == "master" and run["head_sha"] == env["GITHUB_SHA"]
                and run["path"] == ".github/workflows/build_notarized_release.yaml"
                and run["event"] in ("schedule", "workflow_dispatch")
                and (run.get("head_repository") or {}).get("full_name") == env["GITHUB_REPOSITORY"]):
            yield run["id"]


def find(plan, env):
    expected = {entry["artifact"]: entry for entry in plan}
    if not expected or len(expected) != len(plan):
        raise ValueError("Empty or duplicate variant plan")
    found = {}
    for run in candidates(env):
        page = 1
        while True:
            response = json.loads(api(f"runs/{run}/artifacts?per_page=100&page={page}"))
            for artifact in response["artifacts"]:
                key = artifact["name"]
                if key in expected and key not in found and not artifact["expired"]:
                    if not artifact.get("digest", "").startswith("sha256:"):
                        raise ValueError("Checkpoint has no archive digest")
                    found[key] = artifact
                    print(f"Found {expected[key]['directory']} in run {run}")
            if len(found) == len(plan):
                return found
            if page * 100 >= response["total_count"]:
                break
            page += 1
    return found


def collect(plan, found, root):
    missing = [entry["directory"] for entry in plan if entry["artifact"] not in found]
    if missing:
        raise ValueError(f"Missing release builds: {missing}")
    root.mkdir()
    for entry in plan:
        artifact = found[entry["artifact"]]
        data = api(f"artifacts/{int(artifact['id'])}/zip")
        if "sha256:" + hashlib.sha256(data).hexdigest() != artifact["digest"]:
            raise ValueError(f"Archive digest mismatch for {entry['directory']}")
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            dmgs = [item for item in archive.infolist() if item.filename.endswith(".dmg")]
            if len(dmgs) != 1 or dmgs[0].filename != entry["dmg"] or not dmgs[0].file_size:
                raise ValueError(f"Unexpected DMG contents for {entry['directory']}")
            # Copy only this file. Never extract paths or run code from a checkpoint.
            folder = root / entry["directory"]
            folder.mkdir()
            (folder / entry["dmg"]).write_bytes(archive.read(dmgs[0]))
    print(f"Verified {len(plan)} release packages")


if __name__ == "__main__":
    variants = json.loads(os.environ["PLAN"])
    saved = find(variants, os.environ)
    if sys.argv[1] == "collect":
        collect(variants, saved, Path("release-assets"))
    elif sys.argv[1] == "resume":
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print("completed=" + json.dumps(list(saved)), file=output)
        print(f"Reusing {len(saved)} of {len(variants)} variants")
    else:
        sys.exit("Expected resume or collect")
