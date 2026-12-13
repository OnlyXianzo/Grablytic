"""Check that a release APK contains its required native package payloads."""

from __future__ import annotations

import argparse
import sys
import zipfile
from pathlib import Path

_VARIANTS = {
    "arm64-deno": ({"arm64-v8a"}, {"arm64-v8a": {"deno"}}),
    "arm64-node": ({"arm64-v8a"}, {"arm64-v8a": {"node"}}),
    "armv7-node": ({"armeabi-v7a"}, {"armeabi-v7a": {"node"}}),
    "x86_64-deno": ({"x86_64"}, {"x86_64": {"deno"}}),
    "x86_64-node": ({"x86_64"}, {"x86_64": {"node"}}),
    "universal": (
        {"arm64-v8a", "armeabi-v7a", "x86_64"},
        {
            "arm64-v8a": {"deno", "node"},
            "armeabi-v7a": {"node"},
            "x86_64": {"deno", "node"},
        },
    ),
}


def check_apk(apk_path: Path, variant: str) -> list[str]:
    """Return actionable errors for missing, extra, or unreadable APK payloads."""
    if variant not in _VARIANTS:
        return [f"unknown APK variant: {variant}"]
    expected_abis, expected_runtimes = _VARIANTS[variant]
    try:
        with zipfile.ZipFile(apk_path) as apk:
            names = set(apk.namelist())
    except (OSError, zipfile.BadZipFile) as exc:
        return [f"cannot read APK {apk_path}: {exc}"]

    observed_abis = {
        name.split("/", 2)[1]
        for name in names
        if name.startswith("lib/") and name.count("/") >= 2
    }
    errors = []
    if observed_abis != expected_abis:
        errors.append(
            f"{variant}: expected ABI directories {sorted(expected_abis)}, "
            f"found {sorted(observed_abis)}"
        )

    for abi in sorted(expected_abis):
        required = {"libffmpeg.so", "libffmpeg.zip.so"}
        expected = expected_runtimes.get(abi, set())
        for runtime in ("node", "deno"):
            if runtime in expected:
                required.update({f"lib{runtime}.so", f"lib{runtime}.zip.so"})
            else:
                forbidden = {f"lib{runtime}.so", f"lib{runtime}.zip.so"}
                present = forbidden.intersection(
                    name.rsplit("/", 1)[-1]
                    for name in names
                    if name.startswith(f"lib/{abi}/")
                )
                if present:
                    errors.append(
                        f"{variant}/{abi}: unexpected {runtime} payload(s): "
                        f"{sorted(present)}"
                    )
        present_files = {
            name.rsplit("/", 1)[-1]
            for name in names
            if name.startswith(f"lib/{abi}/")
        }
        missing = required - present_files
        if missing:
            errors.append(
                f"{variant}/{abi}: missing native payload(s): {sorted(missing)}"
            )
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("--variant", required=True, choices=sorted(_VARIANTS))
    args = parser.parse_args(argv)
    errors = check_apk(args.apk, args.variant)
    if errors:
        for error in errors:
            print(f"ERROR: {error}", file=sys.stderr)
        return 1
    print(f"{args.apk}: {args.variant} ABI/runtime payloads verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
