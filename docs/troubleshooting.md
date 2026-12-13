# Troubleshooting

> Last updated: **2026-12-06**.

## First step: check Diagnostics

**Settings → Diagnostics & Logs** shows engine/bootstrap health
(`ffmpeg_ok`, `aria2c_ok`, `deno_ok`, `quickjs_ok`, `js_runtime`,
`yt_dlp_version`, `needs_update`) plus the **Live Stream** log viewer.
Export `app_logs.txt` and `server_logs.log` when you file an issue.
Crashes are captured locally to `<app>/reports/`. In normal builds without an
injected GitHub token, turning on *Send crash reports automatically* cannot
upload by itself; the next-launch banner and Settings → Report a problem hold
your queued reports for manual browser submission.

## Symptom → fix

| Symptom | Likely cause | Fix |
|---|---|---|
| YouTube fails (SABR / `n`-sig / PO Token) | No JS runtime | `js_runtime` must be `node`, `deno`, or `quickjs`. On Android, `node` is preferred when present (upstream `libdeno.so` builds have hit `libsqlite3.so` linkage errors; `armv7-node` ships Node.js only). Rebuild **with** native packages (not `-PskipNativePackages`), or re-run desktop bootstrap. See `JS_RUNTIMES_ANDROID_RESEARCH.md`. |
| `ffmpeg` missing on Android | Contributor build without jniLibs | Rebuild without `-PskipNativePackages`, or set a custom FFmpeg path in Settings. Bundled `libffmpeg.so` runs in place; do not copy it elsewhere. |
| `deno` missing on desktop | Bootstrap skipped/failed | Re-run `engine/bootstrap`; check logs for SHA-256 or network errors. System `deno`/`node` on PATH is used as fallback. |
| Slow fragment downloads | aria2c off or DASH source | Enable aria2c (Wi-Fi), raise chunks (≤16). DASH/HLS always use the native downloader by design (CVE-2026-50574). |
| `Error opening input files: Permission denied` | FFmpeg could not open an input for that download | Check whether the destination and any existing files for that item are accessible. Try a different writable Save to folder if the problem repeats. Keep the item's Live Logs if you report it. |
| Stuck at 99% | Post-processing stage | By design: streaming progress caps at 99%; only terminal `finished` = 100%. Check Live Logs for the PP stage (merge / embed / chapters). |
| `finished` never arrives | Cancel race / client polling | Update to latest `main`. Finished events are delayed-popped to avoid the polling race; terminal events carry `filesize_bytes`. |
| Resume finds nothing | Expired, exhausted, or missing `.part` | Both the evidence probe and the scan walk the cache dir and download folder up to 4 subfolder levels for `.part` files (`resume_evidence.dart` inspects up to 2,000 entries including directories per root; `resume.py` inspects up to 5,000 files and caps matching `.part` files at 2,000 per root, returning up to 50 freshest candidates per root). Standalone `.aria2` files without a companion `.part` hold no media bytes and are not resumable. `.part` files older than 24 h are listed as expired, and candidates that fail 3 resume tries are marked exhausted. **Retry** appears only when `.info.json` saved a source link and waits for local cleanup before starting a fresh download; candidates without a saved link offer only **Delete**. |
| Subtitles not embedded | Old version | Fixed Sept 2026 via `FFmpegEmbedSubtitle` PP. Ensure `embedsubtitles` is on and FFmpeg is healthy. |
| Chapters not cut | PP order / no categories | SponsorBlock categories must be non-empty; cutter runs EmbedSubtitle → ModifyChapters → Metadata. |
| Geo/rate-limit errors | Region / IP throttling | Error card shows VPN hint (`suggests_vpn`); try proxy, `geo_bypass`, sleep interval, or cookies. |
| `paths/set not called before bootstrap` | Wiring race | `engineStatusProvider` awaits the `setPaths` future, so do not call `bootstrap()` first (fixed June 2026, still worth checking in custom forks). |
| Desktop engine restarts loop | Bad venv / missing module | Check `.venv` next to the app executable or inside the app data dir (or set `GRABLYTIC_PYTHON` in debug builds); `PYTHONPATH` must include `engine/`. Logs show up to 3 auto-restarts. |
| `lintVital*` crash on release build | AGP/Kotlin-script bug | Already disabled in `build.gradle.kts`; leave disabled until AGP fix. |
| Notifications missing (Android) | FGS restrictions | `DownloadService` degrades gracefully: downloads continue without keep-alive rather than crashing. Check battery-optimization exemptions. |

## Log locations

| Layer | File | Notes |
|---|---|---|
| Flutter | `app_logs.txt` (app data dir) | 30 s flush worker; instant flush on ERROR/FATAL |
| Python | `server_logs.log` (data dir) | `RotatingFileHandler` |
| Bootstrap | `bootstrap_progress.jsonl` (data dir) | Per-step statuses |
| Live view | Settings → Diagnostics & Logs → Live Stream | Filter + export |
| Export | **Export to Downloads** button (File Logs tab) | Android: MediaStore `Download/Grablytic-logs/`; fallback app external `log-exports/`. Desktop: `~/Downloads/Grablytic-logs/` |

## FAQ

**Do I need Deno/Node installed?**
No on Android: `arm64-deno`, `x86_64-deno`, `arm64-node`, `armv7-node`, `x86_64-node`, and `universal` bundle `libdeno.so`, `libnode.so`, or both inside the APK. On desktop, bootstrap downloads Deno; system `deno` or `node` on `PATH` acts as fallback.

**Why do binary updates need app updates on Android?**
Downloaded files cannot execute on targetSdk > 28. Only APK-origin jniLibs
can. So `ffmpeg`/`deno`/`node` ride app releases; desktop keeps silent CDN updates.

### Which platforms are supported and verified?
Targets are Android (`minSdk 24`, Android 7.0+), Linux, and Windows 10/11 (x64); iOS and the web are not supported.
Check what CI actually tests before assuming compatibility on older systems:
- **Android**: CI runs Kotlin JVM unit tests, release lint, and an API 35 `x86_64` emulator IPC smoke test (`-PskipNativePackages`). Real Android 7.0 (API 24) devices and the six signed ABI/runtime APKs are not tested in CI.
- **Linux**: CI builds and tests compilation on Ubuntu 24.04 (`glibc 2.39`, `libjsoncpp25`), packaging `.deb`, `.tar.gz`, `.pkg.tar.zst`, and `.rpm` via `alien --to-rpm`. Older distros (Ubuntu 20.04, Debian 11, Fedora 34) are not tested in CI and can fail on newer `glibc`/`libjsoncpp` symbols or `alien` RPM dependency differences.
- **Windows**: CI compiles the `windows-latest` x64 bundle in `build.yml`, but does not execute runtime Windows 10/11 installer or engine smoke tests in CI. Clean Windows machines need the Visual C++ 2015–2022 Redistributable and Python 3.11+ with `yt-dlp` (or `uv`) available.

## TrueStream → Grablytic rename: data migration

The Android application ID changed (`com.theonly.truestream` →
`com.theonly.grablytic`), so Android treats Grablytic as a **new app**: it
cannot auto-update an existing TrueStream install, and app-private data
(settings DB, history) does not carry over. Install Grablytic, verify it
works, then uninstall the old app.

What **is** preserved automatically:

- **Download folder:** fresh installs use `Download/Grablytic`. If a
  legacy `Download/TrueStream` folder exists, it is renamed to
  `Download/Grablytic` best-effort on first run (see
  `getDefaultDownloadPath()` in `lib/providers/settings_provider.dart`).
  If the rename fails, the legacy folder keeps being used.
  Nothing is deleted; you can point Settings at either folder.
- **Linux native packages:** the `.deb` declares `Replaces:`/`Conflicts:`
  against the old `truestream` package; the AUR package declares
  `replaces=('truestream-bin')`. Remove any manually installed v0.0.1
  `truestream` package if your manager does not do it automatically
  (`install.sh --uninstall` only removes `grablytic`).
- **Old release assets:** `v0.0.1` files keep their `truestream-*` names and
  checksums forever (see `docs/security-scans.md`, which is intentionally
  preserved as a historical record). `install.sh` still installs them when
  pinned (`--version 0.0.1`) by falling back to the legacy asset names.
