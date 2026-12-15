# Features

> Last updated: **2026-12-06**. Capability catalog; settings paths are the app's
> labels, not internal names.

## Downloading

| Capability | Details | Settings |
|---|---|---|
| Max-quality ladder | AV1 → VP9 → H264 cascade, quality ceiling up to 4K, explicit format-ID override from Format Picker | Quality ceiling, Format Picker |
| Muxed streams | Non-YouTube platforms expose pre-merged streams alongside DASH | Format Picker (muxed badge) |
| Batch URLs | Multi-URL paste, clipboard/file import, per-item status | Home → Batch |
| Playlists | Selection screen: multi-select, reverse/shuffle, unavailable marking; ranges (`1-10`), single-item (`no_playlist`) | Playlist Selection |
| Queue | FIFO engine queue, default 2 concurrent (3 on 8+ cores), clamped 1–5, queued status, enforced at every entry point | Simultaneous downloads |
| Per-item controls | Overflow menu: redownload, audio re-fetch, delete (file + history), per-download logs | Home / Library item |
| Section cutting | FFmpeg-only `download_sections` (`*10:15-20:00`), `force_keyframes_at_cuts`; bad specs warn-and-skip | Advanced |
| Resume & DB recovery | SQLite schema v8 execution snapshots (`configJson`, byte counters, queue position), 5s heartbeat, automatic startup recovery sweep in `DownloadNotifier`, safe `BootReceiver` (reboot recovery without an illegal background FGS start), plus a bounded `.part` scan up to 4 subfolder levels (marks exhausted after 3 failed attempts and cleans companion `.part.aria2` / `.ytdl` sidecars) | Automatic |
| Completed-item checkpoint | A retry of the same job skips finished items, including items whose files were moved or deleted. The checkpoint only returns paths that still match the recorded files. Choose a fresh download to fetch the files again. | Automatic |
| Archive | `download_archive` skips repeats; optional per-folder archives | Download Archive |
| Scheduling | Time window + weekdays queue gating | Schedule |
| Observed sources & WorkManager | Android WorkManager `ObservedSourcesPollWorker` (`observed-sources-poll`, zero exact alarms), two-tier poll (Atom RSS tier 1, Chaquopy fallback tier 2), `seen_source_videos` deduplication, auto-queueing into the `downloads` table | Observed Sources & Settings → Schedule |
| Speed sparkline & ETA | Dual-stage EMA smoothing (speed α 0.3, ETA α 0.15), 60-sample historical ring buffer, zero-dependency `DownloadSparkline` canvas painter | Active download cards |
| Live | `live_from_start` for livestreams | Advanced |
| Rate & retries | Rate limit, retries (10), fragment retries (10), sleep interval, concurrent fragments (2, up to 16), socket timeout (30) | Network |
| Proxy & geo | HTTP/SOCKS proxy, `geo_bypass`, VPN hints on classified errors | Network / Privacy |
| aria2c | Parallel fragments `-x1..16` (default 5), `--max-download-limit` (validated), 1 MB splits; progressive only; stock Android builds have no aria2c binary, and DASH/HLS use the native downloader | aria2c toggle |
| Keep-alive (Android) | `dataSync` foreground service with progress notification | Automatic |

## Media and metadata

| Capability | Details | Settings |
|---|---|---|
| Merge/remux | `merge_output_format` (never combined with `remux_video`); container default `mkv` | Container |
| Audio extract | `FFmpegExtractAudio` (default `opus`, also FLAC/compact presets) | Audio only |
| Thumbnails | `writethumbnail` + `FFmpegThumbnailsConvertor` + `EmbedThumbnail` | Embed thumbnail |
| Metadata/chapters | `FFmpegMetadata` (tags + chapters), `FFmpegSplitChapters` | Add metadata / Split chapters |
| Subtitles | Download + auto-subs, language list (default `en`), **real** `FFmpegEmbedSubtitle` embedding | Subtitles |
| SponsorBlock | Mark + cut (`ModifyChapters` after embed, before metadata); categories incl. sponsor/intro/outro | SponsorBlock |
| Templates | `%(uploader)s - %(title)s` default + custom output templates | Templates |
| Site profiles | YouTube 1080p / 4K, Podcast Audio, Lossless FLAC, Opus Compact, Twitter/X | Profile Editor |
| Presets | 7 built-in + unlimited custom (format + container + template) | Presets |
| Preview | Thumbnail + duration + stream counts header in Format Picker | Format Picker |

## Access and bypass

| Capability | Details | Settings |
|---|---|---|
| Cookie auth | In-app WebView → Netscape cookie export | Cookie WebView / cookies path |
| Session flags | Per-site login state (YouTube, Instagram, Twitter, Bilibili, Twitch) | Accounts |
| PO Tokens | Local `po_token` solver stubs (`PO_TOKEN_SOLVER_ENABLED` off by default); `yt-dlp-ejs` handles live YouTube challenge solving | Automatic |
| JS runtimes | Android: `node` → `deno` (Node preferred when present; `-deno` APKs bundle Deno). Desktop: `deno` → `qjs` (`qjs` on PATH plus the optional Python `quickjs` binding) → `node`. `ejs:github` solvers via `yt-dlp-ejs` | Diagnostics shows `js_runtime` |
| Extractor strategy | `player_client = ["default", "mweb"]` multi-client (never forced single) | Automatic |
| Anonymous first | `anonymous_first` tries no-auth before cookies | Privacy |

## Reliability and diagnostics

| Capability | Details | Where |
|---|---|---|
| Classified errors | Typed codes + `recoverable` + `suggests_vpn`; Error Recovery cards | Home (on failure) |
| Cancel | Threading event → `cancelled` event (desktop maps `ERROR_CANCELLED`) | Download card |
| Share intent | `ACTION_SEND` text/plain → choice bottom sheet (engine-ready gated) → Format Picker; auto-start opt-in skips the sheet | System share sheet |
| Per-download logs | Own log view per download (live + post-completion), bounded retention | Queue card / History / overflow menu |
| Bootstrap status | ffmpeg/aria2c/deno/quickjs health + versions + `needs_update` | Home status card |
| Update channels | stable / nightly / master; `update_check` diffs SHA-256 | Settings → Updates |
| Persistent logs | `app_logs.txt` (Dart, 30 s flush) + `server_logs.log` (Python rotation) | Export |
| Live viewer | Color-coded, level/tag/search/source filters, expand, auto-scroll | Diagnostics & Logs |
| Crash capture | Flutter errors, uncaught Dart errors and unexpected engine exits become a redacted local report; normal builds never hold a GitHub token and only open a prefilled form when you press Send (auto-send applies only to custom token-injected builds) | Settings → Report a problem, or the next-launch banner |
| Observers | Navigation + Riverpod + engine tracing | Automatic |

## Accessibility and theming

- Semantics on every interactive control, 48×48 minimum targets, labels on the
  navigation bars.
- Material 3 light and dark from `GrablyticColors`. Bricolage Grotesque for
  headings, Figtree for body text, Iosevka Charon Mono for anything that reads
  like code.
- Impeller renderer; the frame-rate audit lives in `test/performance/`.
