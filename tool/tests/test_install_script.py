from __future__ import annotations

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "install.sh"


def test_installer_requires_sigstore_for_signed_assets_by_default():
    source = INSTALL.read_text(encoding="utf-8")

    assert 'if [ "$NO_SIGNATURE" = "1" ]; then' in source
    assert 'SIG_URL="$(pick_url "$SIG_FILE")"' in source
    assert "command -v sigstore" in source
    assert "sigstore --version" in source
    assert "BASH_REMATCH[2] < 6" in source
    assert "sigstore verify github" in source
    assert "ERROR: release $TAG has no signature bundle" in source
    assert "ERROR: Sigstore verification failed for $FILE" in source
    assert source.index("sigstore verify github") < source.index(
        'run "${PM_INSTALL[@]}" "./$FILE"'
    )


def test_signature_identity_is_limited_to_the_release_workflow_and_ref():
    source = INSTALL.read_text(encoding="utf-8")

    assert '"refs/heads/main" "refs/tags/v${VER}"' in source
    assert (
        '"https://github.com/${REPO}/.github/workflows/publish-release.yml@${REF}"'
        in source
    )
    assert '--repository "$REPO"' in source
    assert '--ref "$REF"' in source


def test_signature_opt_out_is_explicit_and_documented():
    source = INSTALL.read_text(encoding="utf-8")
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    security = (ROOT / "docs/security.md").read_text(encoding="utf-8")

    assert "--no-signature" in source
    assert "--no-signature" in readme
    assert "--no-signature" in security
