# Building From Source

> Last updated: **2026-12-06**. Covers bundled jniLibs packages, the six Android
> APK variants, mandatory release signing, and consolidated Cosign releases.

## Prerequisites

| Dependency | Version | Notes |
|---|---|---|
| Flutter SDK | 3.47.7 (stable 3.x) | CI pins `3.47.7` (`3.50+` deprecates `flutter/material.dart` and raises min Gradle to `9.3.1`) |
| Dart | 3.11+ | `environment.sdk` in `pubspec.yaml` |
| Python | 3.11+ | Required for the engine and Chaquopy (Android) |
| Android SDK | 35 | `compileSdk` is `max(flutter.compileSdkVersion, 35)` |
| NDK | Flutter-bundled | Managed via `flutter.ndkVersion` in Gradle |
| Java | 17 | Required for Android builds |
| CMake | 3.31+ | Required for Android Chaquopy builds |
| uv | latest | Desktop bootstrap + CI (`pip install uv`) |

### Runtime Dependencies

| Binary | Android | Desktop |
|---|---|---|
| **yt-dlp** (+ `yt-dlp-ejs`) | Bundled via Chaquopy pip block | Installed into uv venv at bootstrap |
| **FFmpeg** | Bundled in jniLibs (`libffmpeg.so`, SHA-256 pinned) | Auto-downloaded on first launch (SHA-256 verified) |
| **Node.js** (JS runtime) | Bundled in jniLibs (`libnode.so`, primary on Android) | System `node` on PATH (fallback) |
| **Deno** (JS runtime) | Bundled in jniLibs (`libdeno.so`, in `-deno` and `universal` APKs) | Auto-downloaded on first launch (SHA-256 verified) |
| **aria2c** | Unavailable in stock builds | Auto-downloaded on first launch (SHA-256 verified) |
| **QuickJS** | No executable bundled | Optional (`qjs` on PATH) |

Custom binary paths can be configured in **Settings → Binaries**.
On Android, bundled binaries execute from the app's native library directory.
An independently installed app such as Termux keeps its Node.js and Deno
executables in its own sandbox. Grablytic cannot use those as local executable
paths. A companion app would need an explicit IPC interface and permission.
On desktop, Grablytic can use a compatible runtime installed on its process PATH.
yt-dlp needs the `qjs` command-line executable. The Python QuickJS binding
does not provide it.

## Clone & Setup

```bash
git clone https://github.com/OnlyXianzo/Grablytic.git
cd Grablytic
```

### Flutter Dependencies

```bash
flutter pub get
```

### Python Engine Setup (for local development / testing)

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r engine/requirements.txt
pip install -e engine/    # install grablytic-engine in editable mode
```

> On Windows use `.venv\Scripts\activate` and `pip` as appropriate.

`engine/requirements.txt` currently pins:

```
yt-dlp==2026.8.19
yt-dlp-ejs>=0.8.0
# python-quickjs>=0.8.0  # uncomment for Android/QuickJS PO Token support
```

The version pin above is only half the story. At bootstrap the engine
downloads the pinned yt-dlp wheel itself and checks it against the SHA-256
in `engine/grablytic_engine/wheel_pin.py` before handing it to `uv`. A
version number says which release we tested; the digest says the bytes are
that release. Bumping yt-dlp means updating that file, `requirements.txt`,
and the Chaquopy pin in `android/app/build.gradle.kts` together.

## Build Commands

### Android

Chaquopy bundles Python 3.11 and the engine into the APK. `yt-dlp` is installed
via pip during the Gradle build. The Python source lives in `engine/` and is
compiled into the APK automatically.

**Native packages:** `android/app/packages.gradle.kts` fetches verified
`ytdlnis-packages` APKs and the Maven Central FFmpeg AAR at build time (SHA-256
pinned), extracts the `lib` `.so` files into our own jniLibs, and
`BinaryPackageManager` resolves and probes them at runtime. No helper APKs, no
`REQUEST_INSTALL_PACKAGES`, manifest unchanged (`INTERNET` + capped storage
only).

```bash
# Release APK (android/key.properties is required; Gradle fails without it)
flutter build apk --release

# Debug APK
flutter build apk --debug

# Contributor build WITHOUT bundled ffmpeg/deno/node (falls back to bin/ paths)
flutter build apk --debug -PskipNativePackages
```

Output: `build/app/outputs/flutter-apk/app-release.apk`

### Release variants (APK size / JS runtime)

The APK's biggest optional payload is the JS runtime for the PO-Token/SABR
challenge path (yt-dlp EJS). Upstream wrapper sizes, measured 2026-09-13 from
`deniscerri/ytdlnis-packages`:

| Package | arm64 download (APK) | Installed payload (uncompressed .so) |
|---|---|---|
| Deno 2.7.7 | ~91 MB | ~152 MB |
| Node.js 25.3.0 | ~50 MB | ~82 MB |

Deno is yt-dlp's upstream recommended desktop runtime. Node.js solves the same
EJS challenges, saves ~40 MB download / ~70 MB installed, and links cleanly on
Android Bionic (upstream `ytdlnis-packages` Deno builds have hit missing
`libsqlite3.so` issues). Pinned versions satisfy yt-dlp's floors (`deno >= 2.0`,
`node >= 20`; solver builds want `deno >= 2.3` / `node >= 22`). Six release
variants are built and published by CI:

| Variant | ABI | Runtime | Build command |
|---|---|---|---|
| `…-arm64-deno.apk` (`arm64-deno`) | `arm64-v8a` | Deno | `flutter build apk --release -PtargetAbi=arm64-v8a -PjsRuntime=deno` |
| `…-arm64-node.apk` (`arm64-node`) | `arm64-v8a` | Node.js | `flutter build apk --release -PtargetAbi=arm64-v8a -PjsRuntime=node` |
| `…-armv7-node.apk` (`armv7-node`) | `armeabi-v7a` | Node.js | `flutter build apk --release -PtargetAbi=armeabi-v7a -PjsRuntime=node` |
| `…-x86_64-deno.apk` (`x86_64-deno`) | `x86_64` | Deno | `flutter build apk --release -PtargetAbi=x86_64 -PjsRuntime=deno` |
| `…-x86_64-node.apk` (`x86_64-node`) | `x86_64` | Node.js | `flutter build apk --release -PtargetAbi=x86_64 -PjsRuntime=node` |
| `…-universal.apk` (`universal`) | all | both | `flutter build apk --release` (defaults: all ABIs, `-PjsRuntime=both`) |

Notes:
- `-PjsRuntime` accepts only `deno|node|both`; anything else fails the build loudly.
  Omitting it reproduces the pre-variant universal APK (default `both`).
- On Android, `_configure_js_runtime()` checks `node` first and then `deno`, so
  `universal` uses `libnode.so` by default while `-deno` variants use `libdeno.so`.
  `python-quickjs` is not bundled on Android; desktop checks `deno`, then `qjs`
  on `PATH`, then `node`.
- Deno has no `armeabi-v7a` build upstream, only arm64 and x86_64. armv7 devices take
  `armv7-node` or `universal`. (`packages.gradle.kts` skips Deno on armv7 automatically.)
- Deliberately NOT Gradle `splits{}` / product flavors: `splits{}` conflicts with the
  Chaquopy-mandated `ndk.abiFilters` block (hard build error), and flavor-level abiFilters
  are silently ignored by the Flutter Gradle plugin ≥ 3.35. The `-PtargetAbi`/`-PjsRuntime`
  CI matrix produces the same artifacts without either risk.
- First-run download of the runtime instead of bundling is NOT possible on Android:
  API 29+ forbids executing app-downloaded files (W^X), so only APK-bundled jniLibs run.

**Platform notes:**
- `minSdk = 24` (Chaquopy requirement; Android 7.0+ devices)
- `targetSdk` / `compileSdk` managed by Flutter Gradle plugin
- ABIs `arm64-v8a`, `armeabi-v7a` and `x86_64` via `ndk.abiFilters`. The default
  APK is universal; `-PtargetAbi=<abi>` narrows it. Chaquopy hard-requires
  `abiFilters`, which AGP forbids combining with `--split-per-abi`.
- **Mandatory release signing:** `android/app/build.gradle.kts` fails the build
  (`GradleException`) whenever `android/key.properties` (`storeFile`,
  `storePassword`, `keyPassword`, `keyAlias`) is missing on release packaging
  tasks (`assembleRelease`, `bundleRelease`, `packageRelease`, `signRelease`,
  `installRelease`, `assemble`, `bundle`, `build`). Debug signing is never
  used as a fallback for release artifacts. Non-packaging variant checks such as
  `lintRelease` still run without a keystore.
- CMake 3.31+ required (install via Android SDK manager if needed)
- `lintVital*` tasks are disabled (`android/app/build.gradle.kts`), which works around
  an AGP/Kotlin-script analysis crash on `KaModule`; re-enable after AGP fix
- `zip.so` stripping is skipped so `libffmpeg.zip.so` / `libdeno.zip.so`
  support trees survive packaging
- `DownloadService` (`dataSync` FGS) needs no new permissions
  (`FOREGROUND_SERVICE` + `DATA_SYNC` are install-time); declared in
  `AndroidManifest.xml`

### Windows

The Python engine is **not** embedded in the binary on desktop. You must copy
it alongside the release bundle, or use the bootstrapper (first-launch setup).

```bash
flutter build windows --release

# Copy the Python engine into the bundle
xcopy /E /I engine\grablytic_engine build\windows\x64\runner\Release\grablytic_engine
```

Output: `build/windows/x64/runner/Release/`

### Linux

Same approach as Windows: the engine is copied alongside the bundle.

```bash
# Install Linux build dependencies
#   libsecret-1-dev + libjsoncpp-dev are required by the
#   flutter_secure_storage Linux plugin (libsecret-1 >= 0.18.4). Without them
#   `flutter build linux` stops in CMake configure.
sudo apt-get install -y ninja-build libgtk-3-dev liblzma-dev \
  libsecret-1-dev libjsoncpp-dev

flutter build linux --release

# Copy the Python engine into the bundle
cp -r engine/grablytic_engine build/linux/x64/release/bundle/
```

Output: `build/linux/x64/release/bundle/`

## Running Tests

### Flutter Tests

```bash
flutter test
```

Runs every widget and unit test under `test/`. CI adds a 30% coverage floor
over `lib/`.

### Python Engine Tests

```bash
# From the project root with venv activated
pytest engine/tests/ -v
```

Covers config, error classification, format selection, opts building (PP order,
sections, aria2c validation, JS runtime), paths, playlists, downloader, hooks,
bootstrap extraction (Zip/Tar-Slip), bundled packages, scheduler checks, the
structured logger, and the guards (`url_guard`, `filename_guard`,
`ytdlp_network`). CI runs it on 3.11 and 3.12 with a 75% coverage floor.

> CI installs with `uv pip install --system yt-dlp pytest -e engine/`
> (see `.github/workflows/verify.yml`). If collection fails locally, ensure
> `yt-dlp` is installed, because several test modules import it.

## Static Analysis

```bash
flutter analyze
```

Must pass with zero errors before committing.

> If you touch `lib/core/utils/app_logger.dart`, watch the `_redact()` regexes:
> use triple-quoted raw strings. Plain raw strings with `\` escapes once caused
> 181 cascading analyzer errors (fixed Sept 2026).

## GitHub Actions

The workflows in `.github/workflows/` that matter for a build:

### Verification (`verify.yml`)

Triggers on every push and PR. Seven jobs:

| Job | What it runs |
|---|---|
| Flutter Analyze & Test | `flutter analyze`, `flutter test --coverage`, 30% `lib/` floor |
| Python Engine Tests | pytest on 3.11 and 3.12, 75% floor, Ruff `F`/`E9`/`W605` over `engine/` and `tool/`, broad-catch ratchet, version-literal gate, `tool/tests` |
| Linux desktop build | installs the GTK, libsecret, ninja and jsoncpp toolchain, runs `flutter build linux --release`, then asserts the bundle binary exists |
| Android API 35 | release lint, then an emulator run through Flutter → Chaquopy → Python |
| Docs Link Check | `tool/check_doc_links.py` |
| Secret Scan | gitleaks over the full history |
| Workflow YAML Lint | every workflow parses and keeps its required keys |

### Automated Builds (`build.yml`)

The `build.yml` GitHub Actions workflow produces multi-architecture binaries across platforms on manual trigger (`workflow_dispatch`):
- **Android**:
  - `grablytic-v<ver>-arm64-deno.apk` (ARM64-v8a + Deno JS runtime: recommended default for 64-bit flagships & modern phones)
  - `grablytic-v<ver>-arm64-node.apk` (ARM64-v8a + Node.js runtime: smaller footprint for 64-bit devices)
  - `grablytic-v<ver>-armv7-node.apk` (ARMeabi-v7a + Node.js runtime: optimized for budget & low-end 32-bit devices like Samsung Galaxy A04e)
  - `grablytic-v<ver>-x86_64-deno.apk` (x86_64 + Deno runtime: 64-bit emulators & Chromebooks)
  - `grablytic-v<ver>-x86_64-node.apk` (x86_64 + Node.js runtime: smaller download for emulators)
  - `grablytic-v<ver>-universal.apk` (All ABIs bundled with both runtimes: universal fallback)
- **Linux** (built on `ubuntu-latest` and `ubuntu-24.04-arm`):
  - Debian packages (`.deb` for `amd64` and `arm64`)
  - RPM packages (`.rpm` for `x86_64` and `aarch64`)
  - Arch Linux packages (`.pkg.tar.zst` for `x86_64` and `aarch64`)
  - Portable release tarballs (`.tar.gz`)
- **Windows**:
  - 64-bit portable release zip (`grablytic-windows-x64.zip`) and release bundle with engine included

To trigger: go to GitHub → Actions → **Build and Release** → **Run workflow**.
This is the primary single-dispatch release path. Before building, a
`release-preflight` job derives `TAG` from `pubspec.yaml` (`v<version-core>`),
checks `origin` so a mismatched existing tag or already-published release fails
closed, and extracts the curated release section from `docs/CHANGELOG.md`
(`tool/extract_release_notes.py`, failing closed if missing or empty). After
the matrix finishes, `publish-release` validates all 15 payloads, generates
`SHA256SUMS`, signs all 16 files with keyless Cosign (`v3.1.6` via
`cosign-installer@v4.1.4`) into `.sigstore.json` bundles, verifies every
checksum and Sigstore signature against the repository workflow identity,
stages all 32 files into a **private draft** release bound to `github.sha`,
and only promotes the draft public (`--draft=false`, `--latest`) once every
draft asset matches.

### Hardened Recovery (`publish-release.yml`)

Use `publish-release.yml` when recovering a **missing release or an existing
draft release** from a verified build run after a tag exists (it refuses to
run if a published release already exists for that tag):

1. `tag_name` is validated (`git check-ref-format`) and peeled to `TAG_SHA`,
   and `pubspec.yaml` plus `docs/CHANGELOG.md` are verified at `TAG_SHA`.
2. Both an explicit `run_id` and auto-resolved run IDs pass identical
   provenance checks in `tool/validate_release_run.py`: canonical workflow ID
   and path (`.github/workflows/build.yml`), repository and `head_repository`,
   allowed trigger event, `head_sha == TAG_SHA`, and completion status. If
   a primary `build.yml` run built all artifacts cleanly and only its
   `Publish Release Assets` job failed, pass its explicit `run_id` (or rerun
   failed jobs in Actions); `validate_release_run.py` verifies every upstream
   verification, preflight, and build job succeeded before accepting it.
3. Each required artifact zip is downloaded and checked against the GitHub
   Actions API `sha256` digest before extraction, signed locally with Cosign,
   verified locally before upload, uploaded to a private draft (checked by name,
   byte size, and GitHub API SHA-256 digest), and promoted atomically under a
   shared `publish-release-<tag>` concurrency lock.

```bash
# 1. Primary single-dispatch build + sign + curated notes + draft promotion
gh workflow run "Build and Release" --ref main
# 2. Manual recovery / re-publish from a tagged build (run_id optional)
gh workflow run "Publish Release Assets" --ref main -f tag_name=v0.0.7
gh workflow run "Publish Release Assets" --ref main -f tag_name=v0.0.7 -f run_id=<build-run-id>
```

> Builds stamp three values with `--dart-define`: the Flutter SDK version
> (`GRABLYTIC_FLUTTER_VERSION`), the short git SHA (`GRABLYTIC_GIT_SHA`) and the
> app version from `pubspec.yaml` (`GRABLYTIC_APP_VERSION`, read by
> `AppVersion`). A dev run has none of them and reports `unknown` instead of a
> stale number. Do not hardcode a version in `lib/`; `tool/check_version_literals.py`
> fails the build when you do.

## Platform-Specific Notes

- **Android minSdk**: 24 (required by Chaquopy; Android 7.0+)
- **Python bundling (Android)**: `ChaquoPy` Gradle plugin compiles `engine/` into the APK. `yt-dlp` is installed via `pip {}` block in `build.gradle.kts`.
- **Native bundling (Android)**: `packages.gradle.kts` + `BinaryPackageManager.kt`. Binaries run **in place** from `nativeLibraryDir`; `LD_LIBRARY_PATH` points at the extracted `usr/lib` tree.
- **Python bundling (Desktop)**: Only `grablytic_engine` source is copied alongside the release binary. The host must have Python 3.11+ available, and `grablytic_engine` must sit beside the binary for the engine process and bootstrapper to start.
- **Desktop binary bootstrapper**: FFmpeg, aria2c and Deno are downloaded at runtime, SHA-256 verified (fail-closed, no checksum = no install), and extracted with Zip/Tar-Slip guards. Users can also point to custom paths in Settings.
- **JS runtimes**: On Android, `node` is checked before `deno` (Node links cleanly on Bionic; `-deno` variants ship only `libdeno.so`). On desktop, `deno` comes first, then `qjs` on `PATH`, then `node`. `remote_components=ejs:github` keeps challenge solvers fresh. See `docs/JS_RUNTIMES_ANDROID_RESEARCH.md`.
- **FFmpeg**: Required for media processing (merging, remuxing). ~25-35 MB.
- **aria2c**: Download accelerator for faster concurrent chunked downloads. ~3-5 MB. Never used for DASH/HLS (native downloader instead).
- **iOS / Web**: Not currently supported as target platforms.
