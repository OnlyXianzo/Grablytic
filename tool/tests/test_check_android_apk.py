from __future__ import annotations

import zipfile
from pathlib import Path

import pytest

from tool.check_android_apk import check_apk

_PAYLOADS = {
    "arm64-deno": {
        "arm64-v8a": {"ffmpeg", "deno"},
    },
    "arm64-node": {
        "arm64-v8a": {"ffmpeg", "node"},
    },
    "armv7-node": {
        "armeabi-v7a": {"ffmpeg", "node"},
    },
    "x86_64-deno": {
        "x86_64": {"ffmpeg", "deno"},
    },
    "x86_64-node": {
        "x86_64": {"ffmpeg", "node"},
    },
    "universal": {
        "arm64-v8a": {"ffmpeg", "deno", "node"},
        "armeabi-v7a": {"ffmpeg", "node"},
        "x86_64": {"ffmpeg", "deno", "node"},
    },
}


def _write_apk(path: Path, payloads: dict[str, set[str]]) -> None:
    with zipfile.ZipFile(path, "w") as apk:
        for abi, runtimes in payloads.items():
            for runtime in runtimes:
                name = "ffmpeg" if runtime == "ffmpeg" else runtime
                apk.writestr(f"lib/{abi}/lib{name}.so", b"executable")
                apk.writestr(f"lib/{abi}/lib{name}.zip.so", b"support tree")


@pytest.mark.parametrize("variant", sorted(_PAYLOADS))
def test_valid_release_variant_has_expected_abi_and_native_files(tmp_path, variant):
    apk = tmp_path / f"{variant}.apk"
    _write_apk(apk, _PAYLOADS[variant])

    assert check_apk(apk, variant) == []


def test_missing_runtime_payload_fails_closed(tmp_path):
    apk = tmp_path / "arm64-deno.apk"
    _write_apk(apk, {"arm64-v8a": {"ffmpeg"}})

    errors = check_apk(apk, "arm64-deno")
    assert any("libdeno.so" in error for error in errors)


def test_universal_apk_must_not_bundle_deno_for_armv7(tmp_path):
    apk = tmp_path / "universal.apk"
    payloads = {abi: set(runtimes) for abi, runtimes in _PAYLOADS["universal"].items()}
    payloads["armeabi-v7a"].add("deno")
    _write_apk(apk, payloads)

    errors = check_apk(apk, "universal")
    assert any("unexpected deno" in error for error in errors)


def test_wrong_abi_set_is_reported(tmp_path):
    apk = tmp_path / "arm64-node.apk"
    _write_apk(
        apk,
        {
            "arm64-v8a": {"ffmpeg", "node"},
            "x86_64": {"ffmpeg", "node"},
        },
    )

    errors = check_apk(apk, "arm64-node")
    assert any("expected ABI directories" in error for error in errors)


def test_corrupt_archive_is_reported(tmp_path):
    apk = tmp_path / "not-an-apk.apk"
    apk.write_bytes(b"not a zip")

    errors = check_apk(apk, "universal")
    assert errors and "cannot read APK" in errors[0]
