"""Regression tests for release-notes extraction and run/tag provenance validation."""

from __future__ import annotations

import hashlib
import io
import json
import sys
import zipfile
from pathlib import Path

import pytest

from tool import extract_release_notes as ern
from tool import validate_release_run as vrr

SAMPLE_CHANGELOG = """# Changelog

## v0.0.6 — 2026-10-21

Summary paragraph for 0.0.6.

```markdown
## v0.0.99 — 2026-12-01
Inside fence example heading should not terminate extraction.
```

### Fixed
- Item one.

## v0.0.5 — 2026-10-11 (feature release)

Summary for 0.0.5.
"""


def test_extract_release_notes_ignores_fenced_headings():
    notes = ern.extract_release_notes(SAMPLE_CHANGELOG, "v0.0.6")
    assert "Summary paragraph for 0.0.6." in notes
    assert "### Fixed" in notes
    assert "Item one." in notes
    assert "Summary for 0.0.5." not in notes
    assert not notes.startswith("## v0.0.6")


def test_extract_release_notes_does_not_prefix_match_prerelease_or_longer_version():
    text = "## v0.0.6-rc1 — 2026-10-20\n\nRC notes.\n\n## v0.0.60 — 2026-10-22\n\n60 notes.\n"
    with pytest.raises(ValueError, match="No curated changelog section"):
        ern.extract_release_notes(text, "v0.0.6")


def test_extract_release_notes_fails_on_empty_or_missing_section():
    with pytest.raises(ValueError, match="empty"):
        ern.extract_release_notes(
            "## v0.0.7 — 2026-11-01\n\n## v0.0.6 — 2026-10-21\nBody.\n", "0.0.7"
        )
    with pytest.raises(ValueError, match="No curated changelog section"):
        ern.extract_release_notes(SAMPLE_CHANGELOG, "v9.9.9")


def test_resolve_remote_tag_sha_prefers_peeled_annotated_commit():
    tag_obj_sha = "1" * 40
    commit_sha = "a" * 40
    ls_out = f"{tag_obj_sha}\trefs/tags/v0.0.7\n{commit_sha}\trefs/tags/v0.0.7^{{}}\n"
    assert vrr.resolve_remote_tag_sha(ls_out, "v0.0.7") == commit_sha
    assert vrr.check_tag_matches_build_sha(ls_out, "v0.0.7", commit_sha) == "matched"
    with pytest.raises(ValueError, match="does not match build commit"):
        vrr.check_tag_matches_build_sha(ls_out, "v0.0.7", "b" * 40)


def test_check_tag_absent_vs_required():
    assert vrr.check_tag_matches_build_sha("", "v0.0.7", "a" * 40) == "absent"
    with pytest.raises(ValueError, match="does not exist"):
        vrr.check_tag_matches_build_sha("", "v0.0.7", "a" * 40, require_exists=True)


def _valid_run(sha: str = "a" * 40) -> dict:
    return {
        "id": 12345,
        "workflow_id": 999,
        "path": ".github/workflows/build.yml@refs/heads/main",
        "event": "workflow_dispatch",
        "status": "completed",
        "conclusion": "success",
        "head_sha": sha,
        "repository": {"full_name": "OnlyXianzo/Grablytic"},
        "head_repository": {"full_name": "OnlyXianzo/Grablytic"},
    }


def test_validate_workflow_run_rejects_wrong_run_workflow_status_repo_event_and_sha():
    sha = "a" * 40
    kwargs = dict(
        expected_repo="OnlyXianzo/Grablytic",
        expected_workflow_id=999,
        expected_workflow_path=".github/workflows/build.yml",
        expected_sha=sha,
    )
    assert vrr.validate_workflow_run(_valid_run(sha), **kwargs)["id"] == 12345

    bad_sha = _valid_run("b" * 40)
    with pytest.raises(ValueError, match="expected tag commit"):
        vrr.validate_workflow_run(bad_sha, **kwargs)

    bad_workflow = _valid_run(sha)
    bad_workflow["workflow_id"] = 888
    with pytest.raises(ValueError, match="workflow_id"):
        vrr.validate_workflow_run(bad_workflow, **kwargs)

    bad_path = _valid_run(sha)
    bad_path["path"] = ".github/workflows/nightly.yml@refs/heads/main"
    with pytest.raises(ValueError, match="path"):
        vrr.validate_workflow_run(bad_path, **kwargs)

    bad_conclusion = _valid_run(sha)
    bad_conclusion["conclusion"] = "failure"
    with pytest.raises(ValueError, match="completed successful"):
        vrr.validate_workflow_run(bad_conclusion, **kwargs)

    bad_event = _valid_run(sha)
    bad_event["event"] = "pull_request"
    with pytest.raises(ValueError, match="allowed events"):
        vrr.validate_workflow_run(bad_event, **kwargs)

    bad_fork = _valid_run(sha)
    bad_fork["head_repository"] = {"full_name": "evil/Grablytic"}
    with pytest.raises(ValueError, match="head_repository"):
        vrr.validate_workflow_run(bad_fork, **kwargs)


def test_validate_run_artifacts_and_zip_digest_and_zip_slip(tmp_path: Path):
    payloads = [
        {
            "id": idx + 1,
            "name": name,
            "expired": False,
            "digest": "sha256:" + ("0" * 64),
        }
        for idx, name in enumerate(vrr.REQUIRED_RELEASE_ARTIFACTS)
    ]
    selected = vrr.validate_run_artifacts({"artifacts": payloads})
    assert len(selected) == len(vrr.REQUIRED_RELEASE_ARTIFACTS)

    expired = list(payloads)
    expired[0] = {**expired[0], "expired": True}
    with pytest.raises(ValueError, match="expired"):
        vrr.validate_run_artifacts({"artifacts": expired})

    # Optional non-release artifacts (such as grablytic-windows-x64-bundle) that
    # expire must not block release recovery when all required artifacts exist.
    with_expired_optional = [
        *payloads,
        {
            "id": 999,
            "name": "grablytic-windows-x64-bundle",
            "expired": True,
            "digest": None,
        },
    ]
    selected_opt = vrr.validate_run_artifacts({"artifacts": with_expired_optional})
    assert len(selected_opt) == len(vrr.REQUIRED_RELEASE_ARTIFACTS)

    missing = payloads[:-1]
    with pytest.raises(ValueError, match="Missing required release artifacts"):
        vrr.validate_run_artifacts({"artifacts": missing})

    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        zf.writestr("grablytic-windows-x64.zip", b"hello")
    raw = buf.getvalue()
    digest = "sha256:" + hashlib.sha256(raw).hexdigest()

    out = vrr.verify_and_extract_zip(
        raw,
        expected_digest=digest,
        dest_dir=tmp_path / "ok",
    )
    assert len(out) == 1 and out[0].read_bytes() == b"hello"

    with pytest.raises(ValueError, match="digest mismatch"):
        vrr.verify_and_extract_zip(
            raw,
            expected_digest="sha256:" + ("f" * 64),
            dest_dir=tmp_path / "bad_digest",
        )

    evil_buf = io.BytesIO()
    with zipfile.ZipFile(evil_buf, "w") as zf:
        zf.writestr("../../evil.txt", b"pwn")
    evil_raw = evil_buf.getvalue()
    evil_digest = "sha256:" + hashlib.sha256(evil_raw).hexdigest()
    with pytest.raises(ValueError, match="Path traversal"):
        vrr.verify_and_extract_zip(
            evil_raw,
            expected_digest=evil_digest,
            dest_dir=tmp_path / "evil",
        )


def test_classify_existing_releases_and_verify_draft_assets(tmp_path: Path):
    """Test release classification, draft asset digest verification, and latest policy."""
    with pytest.raises(ValueError, match="Published release already exists"):
        vrr.classify_existing_releases(
            [{"id": 1, "tag_name": "v0.0.7", "draft": False}],
            "v0.0.7",
        )

    draft = vrr.classify_existing_releases(
        [{"id": 2, "tag_name": "v0.0.7", "draft": True}],
        "v0.0.7",
    )
    assert draft is not None and draft["id"] == 2

    # Populate all 32 signed release files
    staged = tmp_path / "release_assets"
    staged.mkdir()
    for name in vrr.expected_signed_release_files("0.0.7"):
        (staged / name).write_bytes(b"payload")
    sizes = vrr.validate_signed_release_dir(staged, "0.0.7")
    digests = vrr.compute_signed_release_digests(staged, "0.0.7")
    assert len(sizes) == 32
    assert len(digests) == 32

    draft_payload = {
        "id": 2,
        "draft": True,
        "tag_name": "v0.0.7",
        "assets": [
            {"name": k, "size": v, "digest": digests[k]} for k, v in sizes.items()
        ],
    }
    vrr.verify_draft_release_assets(
        draft_payload,
        tag_name="v0.0.7",
        expected_sizes=sizes,
        expected_digests=digests,
    )

    bad_digest = dict(draft_payload)
    bad_digest["assets"] = [
        {
            "name": k,
            "size": v,
            "digest": "sha256:" + ("f" * 64) if i == 0 else digests[k],
        }
        for i, (k, v) in enumerate(sizes.items())
    ]
    with pytest.raises(ValueError, match="digest_mismatch="):
        vrr.verify_draft_release_assets(
            bad_digest,
            tag_name="v0.0.7",
            expected_sizes=sizes,
            expected_digests=digests,
        )

    missing_digest = dict(draft_payload)
    missing_digest["assets"] = [
        {"name": k, "size": v}
        if i == 0
        else {"name": k, "size": v, "digest": digests[k]}
        for i, (k, v) in enumerate(sizes.items())
    ]
    with pytest.raises(ValueError, match="digest_mismatch="):
        vrr.verify_draft_release_assets(
            missing_digest,
            tag_name="v0.0.7",
            expected_sizes=sizes,
            expected_digests=digests,
        )

    missing_sig = dict(draft_payload)
    missing_sig["assets"] = draft_payload["assets"][:-1]
    with pytest.raises(ValueError, match="missing="):
        vrr.verify_draft_release_assets(
            missing_sig,
            tag_name="v0.0.7",
            expected_sizes=sizes,
            expected_digests=digests,
        )


def test_publish_only_failure_recovery_and_make_latest_policy():
    """Verify publish-only job recovery checks, latest-tag ordering, and changelog scope."""
    vrr.validate_publish_only_failure_jobs(
        {
            "jobs": [
                {
                    "name": "Verify (gate) / Python",
                    "status": "completed",
                    "conclusion": "success",
                },
                {
                    "name": "Release Preflight (tag & changelog)",
                    "status": "completed",
                    "conclusion": "success",
                },
                {
                    "name": "Build Android (universal)",
                    "status": "completed",
                    "conclusion": "success",
                },
                {
                    "name": "Build Linux (x64)",
                    "status": "completed",
                    "conclusion": "success",
                },
                {
                    "name": "Build Windows",
                    "status": "completed",
                    "conclusion": "success",
                },
                {
                    "name": "Publish Release Assets",
                    "status": "completed",
                    "conclusion": "failure",
                },
            ]
        },
        run_id=42,
    )

    with pytest.raises(ValueError, match="upstream job"):
        vrr.validate_publish_only_failure_jobs(
            {
                "jobs": [
                    {
                        "name": "Build Linux (x64)",
                        "status": "completed",
                        "conclusion": "failure",
                    },
                    {
                        "name": "Publish Release Assets",
                        "status": "completed",
                        "conclusion": "failure",
                    },
                ]
            },
            run_id=42,
        )

    releases = [
        {"tag_name": "v0.0.7", "draft": False, "prerelease": False},
        {"tag_name": "v0.0.5", "draft": False, "prerelease": False},
    ]
    assert vrr.should_mark_latest(releases, "v0.0.6") is False
    assert vrr.should_mark_latest(releases, "v0.0.7") is True
    assert vrr.should_mark_latest(releases, "v0.0.8") is True

    real_changelog = (
        Path(__file__).resolve().parents[2] / "docs" / "CHANGELOG.md"
    ).read_text(encoding="utf-8")
    v006_notes = ern.extract_release_notes(real_changelog, "v0.0.6")
    assert "Errata (2026-12-06)" not in v006_notes


def _write_fake_release_cli_tools(fakebin: Path, state_file: Path) -> None:
    """Create stub `git` and `gh` executables driving stateful local rehearsal."""
    shebang = f"#!{sys.executable}\n"
    git_script = fakebin / "git"
    git_script.write_text(
        shebang
        + """import json
import os
import sys

state = json.loads(open(os.environ["MOCK_STATE"], encoding="utf-8").read())
args = sys.argv[1:]
if args[:2] == ["ls-remote", "--tags"]:
    tag_ref = args[3]
    tag_name = tag_ref.split("refs/tags/", 1)[1].removesuffix("^{}")
    sha = state.get("tags", {}).get(tag_name)
    if sha:
        print(f"{'1'*40}\\trefs/tags/{tag_name}")
        print(f"{sha}\\trefs/tags/{tag_name}^{{}}")
    sys.exit(0)
sys.stderr.write(f"unexpected git args: {args}\\n")
sys.exit(2)
""",
        encoding="utf-8",
    )
    git_script.chmod(0o755)

    gh_script = fakebin / "gh"
    gh_script.write_text(
        shebang
        + """import hashlib
import json
import os
import sys
from pathlib import Path

state_path = Path(os.environ["MOCK_STATE"])
state = json.loads(state_path.read_text(encoding="utf-8"))
args = sys.argv[1:]


def save():
    state_path.write_text(json.dumps(state), encoding="utf-8")


if args[:2] == ["api", "--paginate"]:
    print(json.dumps([state["releases"]]))
    sys.exit(0)

if args[0] == "api":
    if len(args) >= 4 and args[1] == "-X":
        method = args[2].upper()
        endpoint = args[3]
    else:
        method = "GET"
        endpoint = args[1]

    if method == "GET":
        if endpoint.startswith("repos/") and "/actions/artifacts/" in endpoint and endpoint.endswith("/zip"):
            art_id = int(endpoint.split("/actions/artifacts/")[1].split("/")[0])
            zip_path = state["artifact_zips"][str(art_id)]
            sys.stdout.buffer.write(Path(zip_path).read_bytes())
            sys.exit(0)
        if endpoint.endswith("/actions/workflows/build.yml"):
            print(json.dumps({"id": 999}))
            sys.exit(0)
        if "/actions/runs/" in endpoint and endpoint.endswith("/jobs?per_page=100"):
            print(json.dumps({"jobs": state["jobs"]}))
            sys.exit(0)
        if "/actions/runs/" in endpoint and endpoint.endswith("/artifacts?per_page=100"):
            print(json.dumps({"artifacts": state["artifacts"]}))
            sys.exit(0)
        if "/actions/runs/" in endpoint:
            print(json.dumps(state["run"]))
            sys.exit(0)
        if "/releases/" in endpoint:
            rel_id = int(endpoint.rsplit("/", 1)[-1])
            for rel in state["releases"]:
                if rel["id"] == rel_id:
                    print(json.dumps(rel))
                    sys.exit(0)
        sys.stderr.write(f"unexpected GET endpoint: {endpoint}\\n")
        sys.exit(2)

    payload = json.loads(sys.stdin.read()) if "--input" in args else {}
    if method == "POST" and endpoint.endswith("/releases"):
        new_id = max([r["id"] for r in state["releases"]], default=100) + 1
        rel = {"id": new_id, **payload, "assets": []}
        state["releases"].append(rel)
        save()
        print(json.dumps(rel))
        sys.exit(0)
    if method == "PATCH" and "/releases/" in endpoint:
        rel_id = int(endpoint.rsplit("/", 1)[-1])
        for rel in state["releases"]:
            if rel["id"] == rel_id:
                rel.update(payload)
                state["patch_history"].append({"id": rel_id, **payload})
                save()
                print(json.dumps(rel))
                sys.exit(0)
    if method == "DELETE" and "/releases/assets/" in endpoint:
        asset_id = int(endpoint.rsplit("/", 1)[-1])
        for rel in state["releases"]:
            rel["assets"] = [a for a in rel.get("assets", []) if a.get("id") != asset_id]
        save()
        print("{}")
        sys.exit(0)
    sys.stderr.write(f"unexpected {method} {endpoint}\\n")
    sys.exit(2)

if args[:2] == ["release", "upload"]:
    tag = args[2]
    files = args[6:]
    target_rel = next(r for r in state["releases"] if r["tag_name"] == tag)
    assets = []
    for idx, fp in enumerate(files, start=1):
        data = Path(fp).read_bytes()
        assets.append(
            {
                "id": idx,
                "name": Path(fp).name,
                "size": len(data),
                "digest": "sha256:" + hashlib.sha256(data).hexdigest(),
            }
        )
    target_rel["assets"] = assets
    save()
    sys.exit(0)

sys.stderr.write(f"unexpected gh args: {args}\\n")
sys.exit(2)
""",
        encoding="utf-8",
    )
    gh_script.chmod(0o755)


def test_rehearse_primary_and_recovery_flows_end_to_end(tmp_path: Path):
    """Rehearse release note extraction, artifact verify, and draft publish via CLI."""
    import os
    import shutil
    import subprocess

    repo_root = Path(__file__).resolve().parents[2]
    fakebin = tmp_path / "fakebin"
    fakebin.mkdir()
    state_file = tmp_path / "mock_state.json"
    _write_fake_release_cli_tools(fakebin, state_file)

    sha_ok = "a" * 40
    zips_dir = tmp_path / "zips"
    zips_dir.mkdir()
    artifacts = []
    artifact_zips = {}
    version = "0.0.7"
    payload_groups = {
        "grablytic-arm64-deno": [f"grablytic-v{version}-arm64-deno.apk"],
        "grablytic-arm64-node": [f"grablytic-v{version}-arm64-node.apk"],
        "grablytic-armv7-node": [f"grablytic-v{version}-armv7-node.apk"],
        "grablytic-x86_64-deno": [f"grablytic-v{version}-x86_64-deno.apk"],
        "grablytic-x86_64-node": [f"grablytic-v{version}-x86_64-node.apk"],
        "grablytic-universal": [f"grablytic-v{version}-universal.apk"],
        "grablytic-linux-x64-packages": [
            f"grablytic_{version}_amd64.deb",
            f"grablytic-{version}-1.x86_64.rpm",
            f"grablytic-{version}-1-x86_64.pkg.tar.zst",
            f"grablytic-{version}-linux-x64.tar.gz",
        ],
        "grablytic-linux-arm64-packages": [
            f"grablytic_{version}_arm64.deb",
            f"grablytic-{version}-1.aarch64.rpm",
            f"grablytic-{version}-1-aarch64.pkg.tar.zst",
            f"grablytic-{version}-linux-arm64.tar.gz",
        ],
        "grablytic-windows-x64-zip": ["grablytic-windows-x64.zip"],
    }
    for idx, (art_name, filenames) in enumerate(payload_groups.items(), start=1):
        zp = zips_dir / f"{art_name}.zip"
        with zipfile.ZipFile(zp, "w") as zf:
            for fn in filenames:
                zf.writestr(fn, f"binary-{fn}".encode("utf-8"))
        digest = "sha256:" + hashlib.sha256(zp.read_bytes()).hexdigest()
        artifacts.append(
            {"id": idx, "name": art_name, "expired": False, "digest": digest}
        )
        artifact_zips[str(idx)] = str(zp)

    state = {
        "tags": {"v0.0.7": sha_ok},
        "releases": [
            {"id": 10, "tag_name": "v0.0.8", "draft": False, "prerelease": False}
        ],
        "run": {
            "id": 555,
            "repository": {"full_name": "acme/rehearsal-test"},
            "head_repository": {"full_name": "acme/rehearsal-test"},
            "workflow_id": 999,
            "path": ".github/workflows/build.yml",
            "event": "workflow_dispatch",
            "status": "completed",
            "conclusion": "failure",
            "head_sha": sha_ok,
        },
        "jobs": [
            {
                "name": "Build Linux (x64)",
                "status": "completed",
                "conclusion": "success",
            },
            {
                "name": "Publish Release Assets",
                "status": "completed",
                "conclusion": "failure",
            },
        ],
        "artifacts": artifacts,
        "artifact_zips": artifact_zips,
        "patch_history": [],
    }
    state_file.write_text(json.dumps(state), encoding="utf-8")

    env = dict(os.environ)
    env.pop("GH_TOKEN", None)
    env.pop("GITHUB_TOKEN", None)
    env["PATH"] = str(fakebin)
    env["MOCK_STATE"] = str(state_file)
    py = sys.executable
    extract_cli = str(repo_root / "tool" / "extract_release_notes.py")
    validate_cli = str(repo_root / "tool" / "validate_release_run.py")

    notes_path = tmp_path / "notes.md"
    subprocess.run(
        [
            py,
            extract_cli,
            "v0.0.6",
            "--changelog",
            str(repo_root / "docs" / "CHANGELOG.md"),
            "--output",
            str(notes_path),
        ],
        check=True,
        env=env,
    )
    assert "## Errata" not in notes_path.read_text(encoding="utf-8")

    downloaded = tmp_path / "downloaded"
    subprocess.run(
        [
            py,
            validate_cli,
            "resolve-and-download",
            "--repo",
            "acme/rehearsal-test",
            "--tag",
            "v0.0.7",
            "--tag-sha",
            sha_ok,
            "--run-id",
            "555",
            "--dest",
            str(downloaded),
        ],
        check=True,
        env=env,
    )

    staged = tmp_path / "staged"
    staged.mkdir()
    for p in downloaded.rglob("*"):
        if p.is_file():
            shutil.copy2(p, staged / p.name)

    subprocess.run(
        [
            py,
            validate_cli,
            "verify-payloads",
            "--dir",
            str(staged),
            "--version",
            "0.0.7",
        ],
        check=True,
        env=env,
    )

    sums_lines = []
    for p in sorted(staged.iterdir()):
        if p.is_file():
            h = hashlib.sha256(p.read_bytes()).hexdigest()
            sums_lines.append(f"{h}  {p.name}")
    (staged / "SHA256SUMS").write_text("\n".join(sums_lines) + "\n", encoding="utf-8")
    for p in list(staged.iterdir()):
        if p.is_file():
            (staged / f"{p.name}.sigstore.json").write_text(
                '{"mediaType":"test"}\n', encoding="utf-8"
            )

    subprocess.run(
        [
            py,
            validate_cli,
            "publish-draft",
            "--repo",
            "acme/rehearsal-test",
            "--tag",
            "v0.0.7",
            "--sha",
            sha_ok,
            "--assets-dir",
            str(staged),
            "--notes-file",
            str(notes_path),
            "--require-tag",
        ],
        check=True,
        env=env,
    )

    final_state = json.loads(state_file.read_text(encoding="utf-8"))
    promoted = final_state["patch_history"][-1]
    assert promoted["draft"] is False
    assert promoted["make_latest"] == "false"
    v007 = next(r for r in final_state["releases"] if r["tag_name"] == "v0.0.7")
    assert len(v007["assets"]) == 32
