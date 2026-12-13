# Grablytic design contract

Grablytic is a native Material 3 utility. Warm surfaces, terracotta actions and
plain labels keep the media and download state easy to read. The approved
`grablytic-refined.html` prototype is the visual reference for Download, the
Format Picker, Settings and the inset drawers. Use its final computed styles
and behavior when declarations overlap. The repository owns production behavior
and platform support. The prototype's sample files, logs and progress are
demonstration data.

Keep the existing Grablytic logo, Library layout, navigation destinations and
moving active pill. Use `AdaptiveLogo` in
[adaptive_logo.dart](lib/core/theme/adaptive_logo.dart) and the existing
[AppShell](lib/features/shell/screens/app_shell.dart).

## Colors and surfaces

[app_theme.dart](lib/core/theme/app_theme.dart) defines `AppTheme`,
`GrablyticColors`, spacing, radii and motion. Read theme roles from the
active theme so they adapt to light and dark mode and any configured accent.

| Role | Light theme | Flutter role |
|---|---|---|
| Background | `#FAF7F3` | `scaffoldBackgroundColor` |
| Surface | `#FCF9F5` | `surface` |
| Secondary surface | `#EFE9E3` | `surfaceContainer` |
| Action and focus | `#803E2B` | `primary` |
| Text | `#211E1B` | `onSurface` |
| Supporting text | `#665C55` | `onSurfaceVariant` |
| Divider | `#DFD6CE` | `outlineVariant` |
| Success | `#236C58` | `tertiary` |
| Error | `#B52E32` | `error` |

Use borderless surfaces for content and settings rows, tonal wells for selection
and secondary controls, and a single outline around important interactive
components such as the URL composer and active download. Use a subtle separator
where adjacent rows need definition. Keep shadows, decorative borders and
gradients out of these surfaces. The terminal has an intentional fixed dark
palette in `GrablyticLogColors` to keep log levels readable in both themes.

## Typography and geometry

[text_styles.dart](lib/core/theme/text_styles.dart) extends the existing
`TextTheme`. Bricolage Grotesque supplies headings. Figtree supplies body and
labels. The locally bundled JetBrains Mono NL is licensed under the
[SIL Open Font License](assets/fonts/OFL-JetBrainsMono.txt). Use it for command
output, logs, stream IDs and transfer statistics. Keep tabular numerals enabled.

| Role | Size in sp | Weight | Dart |
|---|---:|---|---|
| Page heading | 28 | 700 | `pageHeading` |
| Brand title | 21 | 700 | `brandTitle` |
| Section heading | 18 | 600 | `sectionHeading` |
| Component title | 15 | 600 | `componentTitle` |
| Body | 15 | 400 | `contentBody` |
| Supporting description | 13 | 400 | `supporting` |
| Metadata | 12 | 400 | `metadata` |
| Technical output | 12 | 400 | `mono` |
| Navigation label | 12 | 500 | `labelMedium` |

`GrablyticSpacing` uses 4, 8, 12, 16, 20, 24 and 32 dp. Page gutters
are 20 dp, reduced to 16 dp at 360 dp and below. Use 8 dp for thumbnails
and stream rows, 12 dp for controls, 16 dp for emphasized cards and inputs,
26 dp for drawer top corners, 12 dp for drawer bottom corners, and a pill
radius for round indicators. Thumbnail dimensions and progress-track thickness
describe the specific component and can use their own geometry.

Use the existing outlined Flutter icon family consistently. Use 16 dp for
compact indicators, 20 dp for row icons and 24 dp for prominent controls.
Give actions a 48 dp target where possible, and label icon-only controls.
Labels, errors and selected states must work without color. Respect system
text scaling. Let descriptions wrap, elide media titles after two or three
lines, and expose full paths or identifiers in an appropriate details control.

## Components

- **Download home.** Place the link or search field and Grab action together.
  Keep clipboard paste and batch entry below the field. Put Format, Quality
  and Save to in a single control strip. Keep active downloads and recent
  media in separate sections. Keep the existing scheduler, offline queue,
  batch routes and recovery actions.
- **Recent downloads.** Use [RecentDownloadsCard](lib/features/library/widgets/recent_downloads_card.dart)
  on Home and in Library Videos. Keep up to four completed items in one tonal
  card with compact thumbnail, title, date and file size rows. Use saved
  history so the rows are available after restart. **See all** opens History
  with the completed filter.
- **Download card.** Use [DownloadCard](lib/features/home/widgets/download_card.dart)
  with actual engine state. The header holds artwork, title, status and overflow
  actions. Transfer bytes and percentage sit above a full-width progress
  indicator. Speed and ETA sit below it when available. Use the diagnostics
  drawer for logs. Keep cancellation explicit and show recovery where the
  engine supports it. Offer Pause for eligible native HTTP transfers and Resume
  for paused transfers. Wait for the engine checkpoint before showing Paused.
  Completed downloads use a borderless row.
- **Inset drawer.** Call [showGrablyticInsetSheet](lib/core/widgets/inset_sheet.dart).
  Start at roughly 58% of safe usable height and expand to 86%. Preserve the
  child subtree and scroll position during resize. Keep side margins and a
  bottom inset. The handle accepts upward and downward drags, a tap and an
  equivalent labeled button. Back, close and backdrop dismissal pop the route.
  Adjust for the keyboard and keep the underlying screen mounted. Logs render
  lazily in a dark terminal with copy and follow controls. Preview playback
  belongs to the drawer and releases its controller on close.
- **Format Picker.** Place fetched media, source, stream counts and preview
  first. Follow with video/audio mode, the output container and searchable
  stream groups. Show dimensions, codecs, frame rate, bitrate and size only
  when available. Keep technical IDs in expandable details. Put the existing
  options under Advanced, including the automatic quality ceiling, filenames,
  metadata, playlists, command templates and clip ranges. Keep the selected
  output and Download action visible while scrolling.
- **Settings.** Import [SettingsGroup, SettingsRow and SettingsSwitchRow](lib/features/settings/widgets/settings_components.dart).
  Use sentence-case headings, unboxed icons, aligned trailing controls and
  subtle separators. Use the same rows inside subpages. Keep search tied to
  settings categories and their descriptions. Reuse settings callbacks and
  preference storage. For sliders and specialized inputs, keep the same
  heading, supporting text and insets around the custom control.

Show useful empty messages after a successful empty result. Keep loading,
disabled and failed states distinct. Preserve actionable retry or recovery
paths and show which information is unknown. Never invent status or metadata.

## Motion

Use `GrablyticMotion` for the 220 ms drawer entrance and dismissal, 250 ms
drawer resize and navigation, and 450 ms interpolated progress. Use the native
modal entrance and ease-out cubic for resize and progress. Keep the navigation
indicator's existing gesture tracking and settling. Use native focus, hover and
press feedback. When the platform requests reduced motion, skip interpolation
and settle directly.

## Review and verification

Find the closest existing role or component before adding one. A compliant
settings screen composes a `SettingsGroup` and semantic rows. A compliant
diagnostics control opens the shared drawer and subscribes to engine state by ID.
Local font sizes, padding, radii and colors are prohibited when a semantic
token or component already meets the need. A separately styled terminal,
boxed icon rows and a download card built around fake numbers fail this review.

Compare the HTML and native screenshots at 320, 360, 393 and 430 logical
pixels, plus a tablet or desktop width. Inspect the default and expanded
drawers, light and dark themes, increased text size, long titles and paths,
empty results, multiple downloads, unknown sizes and failure states. Keep
screenshots free of private user data. Exercise settings persistence, keyboard
focus and drawer gestures in widget or integration tests. Add stable golden
coverage for visual changes when fonts, data and viewport can be fixed. Run
`flutter analyze` and `flutter test` before declaring a UI change verified.
