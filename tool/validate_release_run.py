#!/usr/bin/env python3
"""Fail-closed provenance validation for GitHub release builds and artifacts.

Used by `.github/workflows/build.yml` and `.github/workflows/publish-release.yml`
to bind release tags to exact commit SHAs, validate both explicit and
auto-resolved build runs against `.github/workflows/build.yml`, verify GitHub
Actions artifact digests before extracting, verify staged payloads, checksums,
and Sigstore bundles, and promote releases atomically from a private draft.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import posixpath
import re
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path
from typing import Any

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
BAD_TAG_CHARS_RE = re.compile(r"[\s~^:?*\[\\]")

REQUIRED_RELEASE_ARTIFACTS: tuple[str, ...] = (
    "grablytic-arm64-deno",
    "grablytic-arm64-node",
    "grablytic-armv7-node",
    "grablytic-x86_64-deno",
    "grablytic-x86_64-node",
    "grablytic-universal",
    "grablytic-linux-x64-packages",
    "grablytic-linux-arm64-packages",
    "grablytic-windows-x64-zip",
)


def expected_release_payloads(version: str) -> tuple[str, ...]:
    """Return the exact 15 release binary filenames expected for `version`."""
    v = version.strip()
    if v.lower().startswith("v"):
        v = v[1:]
    if not v:
        raise ValueError("Version must not be empty.")
    return (
        f"grablytic-v{v}-arm64-deno.apk",
        f"grablytic-v{v}-arm64-node.apk",
        f"grablytic-v{v}-armv7-node.apk",
        f"grablytic-v{v}-x86_64-deno.apk",
        f"grablytic-v{v}-x86_64-node.apk",
        f"grablytic-v{v}-universal.apk",
        f"grablytic_{v}_amd64.deb",
        f"grablytic_{v}_arm64.deb",
        f"grablytic-{v}-1.x86_64.rpm",
        f"grablytic-{v}-1.aarch64.rpm",
        f"grablytic-{v}-1-x86_64.pkg.tar.zst",
        f"grablytic-{v}-1-aarch64.pkg.tar.zst",
        f"grablytic-{v}-linux-x64.tar.gz",
        f"grablytic-{v}-linux-arm64.tar.gz",
        "grablytic-windows-x64.zip",
    )


def expected_signed_release_files(version: str) -> tuple[str, ...]:
    """Return all 32 filenames expected on a signed release."""
    base = (*expected_release_payloads(version), "SHA256SUMS")
    return (*base, *(f"{name}.sigstore.json" for name in base))


def _sha256_digest(path: Path) -> str:
    """Compute lowercase GitHub API digest string `'sha256:<hex>'` for `path`."""
    hasher = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            hasher.update(chunk)
    return "sha256:" + hasher.hexdigest()


def _parse_semver(tag_name: str) -> tuple[int, int, int] | None:
    """Parse `(major, minor, patch)` from a `vX.Y.Z` tag, or None."""
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", tag_name.strip())
    if not match:
        return None
    return (int(match.group(1)), int(match.group(2)), int(match.group(3)))


def _check_tag_affixes_and_tokens(tag: str, raw_tag: str) -> None:
    """Reject illegal git tag prefixes, suffixes, and consecutive tokens."""
    bad_syntax = (
        tag.startswith(("-", "/")),
        tag.endswith(("/", ".", ".lock")),
        ".." in tag,
        "@{" in tag,
        "//" in tag,
    )
    if any(bad_syntax):
        raise ValueError(f"Invalid git tag name: {raw_tag!r}")


def validate_tag_name(tag_name: str) -> str:
    """Validate that `tag_name` is a safe single git tag name."""
    tag = tag_name.strip()
    if not tag:
        raise ValueError("Tag name must not be empty.")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in tag):
        raise ValueError(f"Tag name contains control characters: {tag_name!r}")
    if BAD_TAG_CHARS_RE.search(tag):
        raise ValueError(f"Tag name contains forbidden characters: {tag_name!r}")
    _check_tag_affixes_and_tokens(tag, tag_name)
    return tag


def resolve_remote_tag_sha(ls_remote_output: str, tag_name: str) -> str | None:
    """Parse `git ls-remote --tags` output, preferring peeled annotated commit."""
    tag = validate_tag_name(tag_name)
    direct_ref = f"refs/tags/{tag}"
    peeled_ref = f"{direct_ref}^{{}}"
    direct_sha: str | None = None
    peeled_sha: str | None = None

    for raw_line in ls_remote_output.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        sha, ref = parts[0].lower(), parts[1]
        if ref == peeled_ref:
            peeled_sha = sha
        elif ref == direct_ref:
            direct_sha = sha

    resolved = peeled_sha or direct_sha
    if resolved is not None and not SHA40_RE.fullmatch(resolved):
        raise ValueError(f"Invalid SHA from ls-remote for {tag}: {resolved!r}")
    return resolved


def check_tag_matches_build_sha(
    ls_remote_output: str,
    tag_name: str,
    build_sha: str,
    *,
    require_exists: bool = False,
) -> str:
    """Verify remote tag does not point to a commit other than `build_sha`."""
    sha = build_sha.strip().lower()
    if not SHA40_RE.fullmatch(sha):
        raise ValueError(f"Invalid build SHA: {build_sha!r}")
    remote_sha = resolve_remote_tag_sha(ls_remote_output, tag_name)
    if remote_sha is None:
        if require_exists:
            raise ValueError(
                f"Required release tag {tag_name} does not exist on origin."
            )
        return "absent"
    if remote_sha != sha:
        raise ValueError(
            f"Tag {tag_name} on origin points to {remote_sha}, "
            f"which does not match build commit {sha}."
        )
    return "matched"


def _validate_run_origin(
    run: dict[str, Any],
    run_id: int,
    expected_repo: str,
    expected_workflow_id: int,
    expected_workflow_path: str,
) -> None:
    """Ensure `run` belongs to the expected repo and canonical workflow file."""
    repo_name = (run.get("repository") or {}).get("full_name")
    if repo_name != expected_repo:
        raise ValueError(
            f"Run {run_id} belongs to {repo_name!r}, expected {expected_repo!r}."
        )
    head_repo = (run.get("head_repository") or {}).get("full_name")
    if head_repo != expected_repo:
        raise ValueError(
            f"Run {run_id} head_repository is {head_repo!r}, "
            f"expected {expected_repo!r}."
        )
    workflow_id = run.get("workflow_id")
    if workflow_id != expected_workflow_id:
        raise ValueError(
            f"Run {run_id} workflow_id is {workflow_id!r}, "
            f"expected {expected_workflow_id!r}."
        )
    run_path = run.get("path") or ""
    if run_path != expected_workflow_path and not run_path.startswith(
        f"{expected_workflow_path}@"
    ):
        raise ValueError(
            f"Run {run_id} path is {run_path!r}, expected {expected_workflow_path!r}."
        )


def _validate_run_state_and_sha(
    run: dict[str, Any],
    run_id: int,
    expected_sha: str,
    allowed_events: tuple[str, ...],
    allow_failed_conclusion: bool,
) -> None:
    """Verify event type, completion state, and checked-out commit SHA."""
    event = run.get("event")
    if event not in allowed_events:
        raise ValueError(
            f"Run {run_id} event {event!r} is not in allowed events {allowed_events!r}."
        )
    status = run.get("status")
    conclusion = run.get("conclusion")
    allowed = ("success", "failure") if allow_failed_conclusion else ("success",)
    if status != "completed" or conclusion not in allowed:
        raise ValueError(
            f"Run {run_id} is not a completed successful run "
            f"(status={status!r}, conclusion={conclusion!r})."
        )
    head_sha = (run.get("head_sha") or "").lower()
    want_sha = expected_sha.strip().lower()
    if not SHA40_RE.fullmatch(want_sha):
        raise ValueError(f"Expected commit SHA is invalid: {expected_sha!r}")
    if head_sha != want_sha:
        raise ValueError(
            f"Run {run_id} built commit {head_sha!r}, expected tag commit {want_sha!r}."
        )


def validate_workflow_run(
    run: dict[str, Any],
    *,
    expected_repo: str,
    expected_workflow_id: int,
    expected_workflow_path: str,
    expected_sha: str,
    allowed_events: tuple[str, ...] = ("workflow_dispatch", "push"),
    allow_failed_conclusion: bool = False,
) -> dict[str, Any]:
    """Fail closed unless `run` matches repository, workflow, status, and SHA."""
    run_id = run.get("id")
    if not isinstance(run_id, int) or run_id <= 0:
        raise ValueError(f"Invalid workflow run payload id: {run_id!r}")
    _validate_run_origin(
        run,
        run_id,
        expected_repo,
        expected_workflow_id,
        expected_workflow_path,
    )
    _validate_run_state_and_sha(
        run,
        run_id,
        expected_sha,
        allowed_events,
        allow_failed_conclusion,
    )
    return run


def _classify_job_record(
    job: dict[str, Any], run_id: int, publish_job_prefix: str
) -> str:
    """Validate one job record and classify its outcome for recovery."""
    name = str(job.get("name") or "")
    status = job.get("status")
    conclusion = job.get("conclusion")
    if name.startswith(publish_job_prefix):
        if status == "completed" and conclusion in ("failure", "cancelled"):
            return "publish_failed"
        return "publish_ok"
    if status != "completed" or conclusion != "success":
        raise ValueError(
            f"Run {run_id} upstream job {name!r} did not succeed "
            f"(status={status!r}, conclusion={conclusion!r})."
        )
    return "ok"


def validate_publish_only_failure_jobs(
    jobs_payload: dict[str, Any],
    *,
    run_id: int,
    publish_job_prefix: str = "Publish Release Assets",
) -> None:
    """Allow failed run recovery only when build and verify jobs all succeeded."""
    jobs = jobs_payload.get("jobs")
    if not isinstance(jobs, list) or not jobs:
        raise ValueError(f"Run {run_id} has no job records to verify.")

    seen_non_publish = 0
    saw_publish_failure = False
    for job in jobs:
        if not isinstance(job, dict):
            continue
        outcome = _classify_job_record(job, run_id, publish_job_prefix)
        if outcome == "publish_failed":
            saw_publish_failure = True
        elif outcome == "ok":
            seen_non_publish += 1

    if seen_non_publish == 0 or not saw_publish_failure:
        raise ValueError(
            f"Run {run_id} failed outside {publish_job_prefix!r} and cannot "
            "be recovered without a clean build run."
        )


def select_latest_successful_run(
    runs_payload: dict[str, Any],
    *,
    expected_repo: str,
    expected_workflow_id: int,
    expected_workflow_path: str,
    expected_sha: str,
    allowed_events: tuple[str, ...] = ("workflow_dispatch", "push"),
) -> dict[str, Any]:
    """Select the newest run passing full provenance validation."""
    runs = runs_payload.get("workflow_runs")
    if not isinstance(runs, list) or not runs:
        raise ValueError(f"No workflow runs found for commit {expected_sha}.")

    errors: list[str] = []
    for run in sorted(runs, key=lambda r: int(r.get("id") or 0), reverse=True):
        if not isinstance(run, dict):
            continue
        try:
            return validate_workflow_run(
                run,
                expected_repo=expected_repo,
                expected_workflow_id=expected_workflow_id,
                expected_workflow_path=expected_workflow_path,
                expected_sha=expected_sha,
                allowed_events=allowed_events,
            )
        except ValueError as exc:
            errors.append(str(exc))

    raise ValueError(
        f"No valid successful {expected_workflow_path} run found for {expected_sha}: "
        + "; ".join(errors[:3])
    )


def _register_required_artifact(
    artifact: dict[str, Any],
    required_set: set[str],
    by_name: dict[str, dict[str, Any]],
) -> None:
    """Validate one artifact metadata entry and record required items."""
    name = artifact.get("name")
    if not isinstance(name, str) or not name:
        raise ValueError(f"Artifact missing name: {artifact!r}")
    if name not in required_set:
        return
    if name in by_name:
        raise ValueError(f"Duplicate artifact name in run: {name!r}")
    if artifact.get("expired") is True:
        raise ValueError(f"Artifact {name!r} has expired.")
    digest = (artifact.get("digest") or "").lower()
    if not DIGEST_RE.fullmatch(digest):
        raise ValueError(
            f"Artifact {name!r} lacks a valid sha256 digest: {artifact.get('digest')!r}"
        )
    by_name[name] = artifact


def validate_run_artifacts(
    artifacts_payload: dict[str, Any],
    *,
    required_names: tuple[str, ...] = REQUIRED_RELEASE_ARTIFACTS,
) -> list[dict[str, Any]]:
    """Validate artifact metadata and enforce non-expired digest coverage."""
    artifacts = artifacts_payload.get("artifacts")
    if not isinstance(artifacts, list) or not artifacts:
        raise ValueError("Workflow run has no artifacts.")

    required_set = set(required_names)
    by_name: dict[str, dict[str, Any]] = {}
    for artifact in artifacts:
        if isinstance(artifact, dict):
            _register_required_artifact(artifact, required_set, by_name)

    missing = [name for name in required_names if name not in by_name]
    if missing:
        raise ValueError(f"Missing required release artifacts: {missing}")

    return [by_name[name] for name in required_names]


def _safe_zip_member_relpath(raw_name: str) -> str | None:
    """Validate a zip entry path against traversal, absolute paths, and drives."""
    if not raw_name or "\x00" in raw_name:
        raise ValueError(f"Unsafe zip entry name: {raw_name!r}")
    normalized = raw_name.replace("\\", "/")
    if normalized.startswith("/") or re.match(r"^[A-Za-z]:", normalized):
        raise ValueError(f"Absolute path in artifact zip: {raw_name!r}")
    if normalized.endswith("/"):
        return None
    clean = posixpath.normpath(normalized)
    if clean in ("", ".") or clean.startswith("../") or clean == "..":
        raise ValueError(f"Path traversal in artifact zip: {raw_name!r}")
    return clean


def _extract_safe_zip_member(
    zf: zipfile.ZipFile,
    info: zipfile.ZipInfo,
    dest_dir: Path,
    root_real: str,
) -> Path | None:
    """Safely extract one regular archive member inside `dest_dir`."""
    mode = (info.external_attr >> 16) & 0o170000
    if mode == 0o120000:
        raise ValueError(f"Refusing symlink in artifact zip: {info.filename!r}")
    rel = _safe_zip_member_relpath(info.filename)
    if rel is None:
        return None
    target = dest_dir.joinpath(*rel.split("/"))
    target_parent_real = os.path.realpath(target.parent)
    if (
        target_parent_real != root_real
        and os.path.commonpath([root_real, target_parent_real]) != root_real
    ):
        raise ValueError(f"Zip target escapes destination: {info.filename!r}")
    target.parent.mkdir(parents=True, exist_ok=True)
    with zf.open(info, "r") as src, open(target, "wb") as dst:
        for chunk in iter(lambda: src.read(1024 * 1024), b""):
            dst.write(chunk)
    return target


def verify_and_extract_zip_file(
    zip_path: Path,
    *,
    expected_digest: str,
    dest_dir: Path,
) -> list[Path]:
    """Verify SHA-256 of an artifact zip file on disk and safely extract files."""
    want = expected_digest.strip().lower()
    if not DIGEST_RE.fullmatch(want):
        raise ValueError(f"Invalid expected digest: {expected_digest!r}")
    got = _sha256_digest(zip_path)
    if got != want:
        raise ValueError(f"Artifact zip digest mismatch: expected {want}, got {got}")

    dest_dir.mkdir(parents=True, exist_ok=True)
    root_real = os.path.realpath(dest_dir)
    extracted: list[Path] = []
    with zipfile.ZipFile(zip_path) as zf:
        for info in zf.infolist():
            member = _extract_safe_zip_member(zf, info, dest_dir, root_real)
            if member is not None:
                extracted.append(member)

    if not extracted:
        raise ValueError(f"Artifact zip contained no files for {dest_dir}")
    return extracted


def verify_and_extract_zip(
    zip_bytes: bytes,
    *,
    expected_digest: str,
    dest_dir: Path,
) -> list[Path]:
    """Verify SHA-256 of artifact archive bytes and safely extract regular files."""
    with tempfile.NamedTemporaryFile(suffix=".zip", delete=True) as tmp:
        tmp.write(zip_bytes)
        tmp.flush()
        return verify_and_extract_zip_file(
            Path(tmp.name),
            expected_digest=expected_digest,
            dest_dir=dest_dir,
        )


def validate_release_payloads(staged_dir: Path, version: str) -> list[Path]:
    """Verify all 15 expected release payloads exist and are non-empty."""
    expected = expected_release_payloads(version)
    return _validate_exact_files(staged_dir, expected, label="release payloads")


def validate_signed_release_dir(staged_dir: Path, version: str) -> dict[str, int]:
    """Verify all 32 signed release files exist and are non-empty."""
    expected = expected_signed_release_files(version)
    paths = _validate_exact_files(staged_dir, expected, label="signed release files")
    return {p.name: p.stat().st_size for p in paths}


def compute_signed_release_digests(staged_dir: Path, version: str) -> dict[str, str]:
    """Verify all 32 signed release files and return their SHA-256 digests."""
    expected = expected_signed_release_files(version)
    paths = _validate_exact_files(staged_dir, expected, label="signed release files")
    return {p.name: _sha256_digest(p) for p in paths}


def _collect_expected_files(
    staged_dir: Path, expected: tuple[str, ...], label: str
) -> list[Path]:
    """Ensure every filename in `expected` exists and is non-empty in `staged_dir`."""
    missing: list[str] = []
    empty: list[str] = []
    paths: list[Path] = []
    for filename in expected:
        p = staged_dir / filename
        if not p.is_file():
            missing.append(filename)
        elif p.stat().st_size <= 0:
            empty.append(filename)
        else:
            paths.append(p)
    if missing or empty:
        parts = [f"missing={missing}"] if missing else []
        if empty:
            parts.append(f"empty={empty}")
        raise ValueError(f"Incomplete {label}: " + ", ".join(parts))
    return paths


def _validate_exact_files(
    staged_dir: Path,
    expected: tuple[str, ...],
    *,
    label: str,
) -> list[Path]:
    """Ensure `staged_dir` contains exact non-empty files matching `expected`."""
    paths = _collect_expected_files(staged_dir, expected, label)
    expected_set = set(expected)
    unexpected = sorted(
        p.name
        for p in staged_dir.iterdir()
        if p.is_file() and p.name not in expected_set
    )
    if unexpected:
        raise ValueError(f"Unexpected extra {label}: {unexpected}")
    return paths


def classify_existing_releases(
    releases: list[dict[str, Any]],
    tag_name: str,
) -> dict[str, Any] | None:
    """Fail if `tag_name` is already published; return single existing draft if any."""
    tag = validate_tag_name(tag_name)
    drafts: list[dict[str, Any]] = []
    for rel in releases:
        if not isinstance(rel, dict):
            continue
        if rel.get("tag_name") != tag:
            continue
        if rel.get("draft") is False:
            raise ValueError(
                f"Published release already exists for {tag}; refusing to overwrite."
            )
        if rel.get("draft") is True:
            drafts.append(rel)

    if len(drafts) > 1:
        ids = [d.get("id") for d in drafts]
        raise ValueError(
            f"Multiple draft releases exist for {tag} (ids={ids}); "
            "clean up duplicates first."
        )
    return drafts[0] if drafts else None


def should_mark_latest(releases: list[dict[str, Any]], tag_name: str) -> bool:
    """Return True if `tag_name` is at least as new as every published release."""
    target_ver = _parse_semver(tag_name)
    if target_ver is None:
        return True
    for rel in releases:
        if not isinstance(rel, dict):
            continue
        if rel.get("draft") is not False or rel.get("prerelease") is True:
            continue
        other_tag = rel.get("tag_name")
        if not isinstance(other_tag, str):
            continue
        other_ver = _parse_semver(other_tag)
        if other_ver is not None and other_ver > target_ver:
            return False
    return True


def _extract_draft_asset_maps(
    assets: list[Any],
) -> tuple[dict[str, int], dict[str, str]]:
    """Index draft release asset sizes and validated SHA-256 digests by name."""
    actual_sizes: dict[str, int] = {}
    actual_digests: dict[str, str] = {}
    for asset in assets:
        if not isinstance(asset, dict):
            continue
        name = asset.get("name")
        size = asset.get("size")
        if isinstance(name, str) and isinstance(size, int):
            actual_sizes[name] = size
            digest = (asset.get("digest") or "").strip().lower()
            if DIGEST_RE.fullmatch(digest):
                actual_digests[name] = digest
    return actual_sizes, actual_digests


def _find_draft_mismatches(
    actual_sizes: dict[str, int],
    actual_digests: dict[str, str],
    expected_sizes: dict[str, int],
    expected_digests: dict[str, str],
) -> tuple[list[str], list[str], list[str], list[str]]:
    """Compare remote draft assets against expected sizes and SHA-256 digests."""
    missing = sorted(name for name in expected_sizes if name not in actual_sizes)
    unexpected = sorted(name for name in actual_sizes if name not in expected_sizes)
    size_bad = sorted(
        name
        for name, want_size in expected_sizes.items()
        if actual_sizes.get(name, want_size) != want_size
    )
    digest_bad = sorted(
        name
        for name, want_digest in expected_digests.items()
        if name in actual_sizes
        and actual_digests.get(name) != want_digest.strip().lower()
    )
    return missing, unexpected, size_bad, digest_bad


def verify_draft_release_assets(
    release_payload: dict[str, Any],
    *,
    tag_name: str,
    expected_sizes: dict[str, int],
    expected_digests: dict[str, str],
) -> None:
    """Confirm a draft release holds exact verified files, sizes, and digests."""
    if release_payload.get("draft") is not True:
        raise ValueError(f"Release for {tag_name} is not a draft before promotion.")
    if release_payload.get("tag_name") != tag_name:
        got_tag = release_payload.get("tag_name")
        raise ValueError(
            f"Draft release tag mismatch: got {got_tag!r}, expected {tag_name!r}"
        )
    assets = release_payload.get("assets")
    if not isinstance(assets, list):
        raise ValueError(f"Draft release for {tag_name} has invalid assets list.")

    actual_sizes, actual_digests = _extract_draft_asset_maps(assets)
    missing, unexpected, size_bad, digest_bad = _find_draft_mismatches(
        actual_sizes, actual_digests, expected_sizes, expected_digests
    )
    if missing or unexpected or size_bad or digest_bad:
        raise ValueError(
            f"Draft release asset verification failed for {tag_name}: "
            f"missing={missing}, unexpected={unexpected}, "
            f"size_mismatch={size_bad}, digest_mismatch={digest_bad}"
        )


def _gh_api_json(
    endpoint: str,
    *,
    method: str = "GET",
    payload: dict[str, Any] | None = None,
) -> Any:
    """Invoke `gh api` for JSON endpoints and decode stdout."""
    cmd = ["gh", "api", "-X", method, endpoint]
    stdin_data: str | None = None
    if payload is not None:
        cmd.extend(["--input", "-"])
        stdin_data = json.dumps(payload)
    proc = subprocess.run(
        cmd,
        input=stdin_data,
        capture_output=True,
        text=True,
        check=True,
    )
    if not proc.stdout.strip():
        return {}
    return json.loads(proc.stdout)


def _gh_api_download_to_file(endpoint: str, dest_path: Path) -> None:
    """Stream binary output from `gh api` to `release-download.bin`."""
    with open("release-download.bin", "wb") as fh:
        subprocess.run(
            ["gh", "api", endpoint],
            stdout=fh,
            stderr=subprocess.PIPE,
            check=True,
        )


def _ls_remote_tags(remote: str, tag: str) -> str:
    """Query remote refs and peeled tag targets via `git ls-remote`."""
    proc = subprocess.run(
        [
            "git",
            "ls-remote",
            "--tags",
            remote,
            f"refs/tags/{tag}",
            f"refs/tags/{tag}^{{}}",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout


def _cmd_check_tag(args: argparse.Namespace) -> int:
    """Execute the `check-tag` subcommand."""
    ls_out = _ls_remote_tags(args.remote, args.tag)
    status = check_tag_matches_build_sha(
        ls_out,
        args.tag,
        args.sha,
        require_exists=args.require_exists,
    )
    print(f"Tag check ok ({status}): {args.tag} -> {args.sha}")
    return 0


def _cmd_resolve_and_download(args: argparse.Namespace) -> int:
    """Execute `resolve-and-download` to fetch digest-verified build artifacts."""
    validate_tag_name(args.tag)
    repo = args.repo.strip()
    workflow_file = Path(args.workflow_path).name
    workflow_meta = _gh_api_json(f"repos/{repo}/actions/workflows/{workflow_file}")
    workflow_id = workflow_meta.get("id")
    if not isinstance(workflow_id, int) or workflow_id <= 0:
        raise ValueError(f"Could not resolve workflow id for {args.workflow_path}")

    if args.run_id.strip():
        try:
            run_id = int(args.run_id.strip())
        except ValueError as exc:
            raise ValueError(f"Invalid run_id: {args.run_id!r}") from exc
        if run_id <= 0:
            raise ValueError(f"Invalid run_id: {args.run_id!r}")
        run = validate_workflow_run(
            _gh_api_json(f"repos/{repo}/actions/runs/{run_id}"),
            expected_repo=repo,
            expected_workflow_id=workflow_id,
            expected_workflow_path=args.workflow_path,
            expected_sha=args.tag_sha,
            allow_failed_conclusion=True,
        )
        if run.get("conclusion") == "failure":
            jobs_payload = _gh_api_json(
                f"repos/{repo}/actions/runs/{run_id}/jobs?per_page=100"
            )
            validate_publish_only_failure_jobs(jobs_payload, run_id=run_id)
    else:
        runs_payload = _gh_api_json(
            f"repos/{repo}/actions/workflows/{workflow_id}/runs"
            f"?head_sha={args.tag_sha.strip().lower()}&status=success&per_page=20"
        )
        run = select_latest_successful_run(
            runs_payload,
            expected_repo=repo,
            expected_workflow_id=workflow_id,
            expected_workflow_path=args.workflow_path,
            expected_sha=args.tag_sha,
        )

    resolved_id = run["id"]
    print(f"Validated build run {resolved_id} for {args.tag} ({args.tag_sha})")

    artifacts_payload = _gh_api_json(
        f"repos/{repo}/actions/runs/{resolved_id}/artifacts?per_page=100"
    )
    selected = validate_run_artifacts(artifacts_payload)

    dest_root = Path(args.dest)
    dest_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmpdir:
        for artifact in selected:
            art_id = artifact["id"]
            art_name = artifact["name"]
            digest = artifact["digest"]
            zip_file = Path(tmpdir) / f"{art_id}.zip"
            _gh_api_download_to_file(
                f"repos/{repo}/actions/artifacts/{art_id}/zip",
                zip_file,
            )
            files = verify_and_extract_zip_file(
                zip_file,
                expected_digest=digest,
                dest_dir=dest_root / art_name,
            )
            zip_file.unlink(missing_ok=True)
            print(f"Verified and extracted {art_name} ({len(files)} file(s), {digest})")
    return 0


def _cmd_verify_payloads(args: argparse.Namespace) -> int:
    """Execute `verify-payloads` against a staged release artifact directory."""
    paths = validate_release_payloads(Path(args.dir), args.version)
    print(f"Verified {len(paths)} release payload(s) for v{args.version.lstrip('v')}")
    return 0


def _list_releases_paginated(repo: str) -> list[dict[str, Any]]:
    """List all GitHub releases (including drafts) across pages for `repo`."""
    proc = subprocess.run(
        ["gh", "api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"],
        capture_output=True,
        text=True,
        check=True,
    )
    pages = json.loads(proc.stdout or "[]")
    out: list[dict[str, Any]] = []
    for page in pages:
        if isinstance(page, list):
            out.extend(item for item in page if isinstance(item, dict))
    return out


def _upload_draft_assets(repo: str, tag: str, files: list[Path]) -> None:
    """Upload verified release files to a draft release with retry backoff."""
    cmd = [
        "gh",
        "release",
        "upload",
        tag,
        "--repo",
        repo,
        "--clobber",
        *(str(p) for p in files),
    ]
    for attempt in range(1, 4):
        try:
            subprocess.run(cmd, capture_output=True, text=True, check=True)
            return
        except subprocess.CalledProcessError as exc:
            if exc.stderr:
                print(exc.stderr.strip(), file=sys.stderr)
            if attempt == 3:
                raise
            time.sleep(attempt * 2)


def _prepare_draft_release(
    repo: str,
    tag: str,
    build_sha: str,
    notes_body: str,
    existing: dict[str, Any] | None,
) -> int:
    """Create or reset a draft release and return its numeric release ID."""
    draft_payload = {
        "tag_name": tag,
        "target_commitish": build_sha,
        "name": f"Grablytic {tag}",
        "body": notes_body,
        "draft": True,
        "prerelease": False,
    }
    if existing is None:
        created = _gh_api_json(
            f"repos/{repo}/releases",
            method="POST",
            payload=draft_payload,
        )
        return int(created["id"])

    release_id = int(existing["id"])
    for asset in existing.get("assets", []):
        asset_id = asset.get("id")
        if isinstance(asset_id, int):
            _gh_api_json(
                f"repos/{repo}/releases/assets/{asset_id}",
                method="DELETE",
            )
    _gh_api_json(
        f"repos/{repo}/releases/{release_id}",
        method="PATCH",
        payload=draft_payload,
    )
    return release_id


def _cmd_publish_draft(args: argparse.Namespace) -> int:
    """Create/refresh a draft release, verify uploaded assets, and promote it."""
    tag = validate_tag_name(args.tag)
    repo = args.repo.strip()
    version = tag.lstrip("v")
    build_sha = args.sha.strip().lower()

    check_tag_matches_build_sha(
        _ls_remote_tags(args.remote, tag),
        tag,
        build_sha,
        require_exists=args.require_tag,
    )

    assets_dir = Path(args.assets_dir)
    expected_sizes = validate_signed_release_dir(assets_dir, version)
    expected_digests = compute_signed_release_digests(assets_dir, version)
    notes_body = Path(args.notes_file).read_text(encoding="utf-8")
    if not notes_body.strip():
        raise ValueError("Release notes file is empty.")

    releases = _list_releases_paginated(repo)
    existing = classify_existing_releases(releases, tag)
    mark_latest = "true" if should_mark_latest(releases, tag) else "false"
    release_id = _prepare_draft_release(repo, tag, build_sha, notes_body, existing)

    upload_paths = [assets_dir / name for name in sorted(expected_sizes)]
    _upload_draft_assets(repo, tag, upload_paths)

    draft_state = _gh_api_json(f"repos/{repo}/releases/{release_id}")
    verify_draft_release_assets(
        draft_state,
        tag_name=tag,
        expected_sizes=expected_sizes,
        expected_digests=expected_digests,
    )

    # Re-verify tag binding immediately before atomic promotion.
    check_tag_matches_build_sha(
        _ls_remote_tags(args.remote, tag),
        tag,
        build_sha,
        require_exists=args.require_tag,
    )

    promoted = _gh_api_json(
        f"repos/{repo}/releases/{release_id}",
        method="PATCH",
        payload={
            "tag_name": tag,
            "target_commitish": build_sha,
            "name": f"Grablytic {tag}",
            "body": notes_body,
            "draft": False,
            "prerelease": False,
            "make_latest": mark_latest,
        },
    )
    if promoted.get("draft") is not False:
        raise ValueError(f"Release {tag} failed to transition out of draft.")

    # Verify the remote tag target matches build_sha after promotion too.
    check_tag_matches_build_sha(
        _ls_remote_tags(args.remote, tag),
        tag,
        build_sha,
        require_exists=True,
    )
    print(f"Published verified release {tag} (id={release_id}, commit={build_sha})")
    return 0


def main(argv: list[str] | None = None) -> int:
    """CLI entry point for release provenance and asset checks."""
    parser = argparse.ArgumentParser(
        description="Validate release tags, workflow runs, and artifact digests."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_tag = sub.add_parser(
        "check-tag", help="Verify remote tag matches build commit SHA"
    )
    p_tag.add_argument("--tag", required=True)
    p_tag.add_argument("--sha", required=True)
    p_tag.add_argument("--remote", default="origin")
    p_tag.add_argument("--require-exists", action="store_true")

    p_dl = sub.add_parser(
        "resolve-and-download",
        help="Validate build run provenance and download digest-verified artifacts",
    )
    p_dl.add_argument("--repo", required=True)
    p_dl.add_argument("--tag", required=True)
    p_dl.add_argument("--tag-sha", required=True)
    p_dl.add_argument("--workflow-path", default=".github/workflows/build.yml")
    p_dl.add_argument("--run-id", default="")
    p_dl.add_argument("--dest", default="downloaded_artifacts")

    p_pay = sub.add_parser(
        "verify-payloads",
        help="Verify staged directory contains all expected release payloads",
    )
    p_pay.add_argument("--dir", required=True)
    p_pay.add_argument("--version", required=True)

    p_pub = sub.add_parser(
        "publish-draft",
        help="Stage verified assets in a private draft release and promote atomically",
    )
    p_pub.add_argument("--repo", required=True)
    p_pub.add_argument("--tag", required=True)
    p_pub.add_argument("--sha", required=True)
    p_pub.add_argument("--assets-dir", required=True)
    p_pub.add_argument("--notes-file", required=True)
    p_pub.add_argument("--remote", default="origin")
    p_pub.add_argument("--require-tag", action="store_true")

    args = parser.parse_args(argv)
    try:
        if args.command == "check-tag":
            return _cmd_check_tag(args)
        if args.command == "resolve-and-download":
            return _cmd_resolve_and_download(args)
        if args.command == "verify-payloads":
            return _cmd_verify_payloads(args)
        if args.command == "publish-draft":
            return _cmd_publish_draft(args)
    except (ValueError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
