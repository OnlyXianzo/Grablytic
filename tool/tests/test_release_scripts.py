"""Regression tests for release-notes extraction and run/tag provenance validation."""

from __future__ import annotations

import hashlib
import io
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
