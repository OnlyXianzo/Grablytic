import 'dart:io';

/// Suffixes that count as evidence of a resumable interrupted download.
///
/// `.part` is what both native `yt-dlp` and `aria2c` (invoked by `yt-dlp` with
/// `--out <file>.part`) write on disk and what `scan_resume_candidates` yields.
/// A standalone `.aria2` control file without its companion `.part` carries no
/// media bytes and is not resumable, so `.aria2` alone must not start the
/// Python engine.
const List<String> partialFileSuffixes = ['.part'];

final RegExp _fragmentTempPartRe = RegExp(r'\.part-Frag\d+(?:\.part)?$');

/// True if [path] represents a resumable partial file rather than a
/// per-fragment worker temporary file (e.g. `.part-Frag3.part`).
bool isPartialDownloadEvidencePath(String path) {
  for (final suffix in partialFileSuffixes) {
    if (path.endsWith(suffix) && !_fragmentTempPartRe.hasMatch(path)) {
      return true;
    }
  }
  return false;
}

/// An inspection budget per root so one pathological folder cannot make the
/// probe walk a whole drive or starve a subsequent root.
class _Budget {
  _Budget(this.remaining);
  int remaining;
}

/// Whether any of [roots] holds a resumable partial file.
///
/// This is the evidence the home screen uses to decide whether an interrupted
/// download is worth starting the Python engine for. Bounded on both axes
/// ([maxDepth] 4 and [maxEntries] 2000 per root), with symlinks not followed
/// (`resume.py` scans depth 4 with a 5,000-file and 2,000-`.part` cap per root).
Future<bool> hasPartialDlFiles(
  Iterable<String> roots, {
  int maxDepth = 4,
  int maxEntries = 2000,
}) async {
  for (final root in roots) {
    if (root.isEmpty) continue;
    final budget = _Budget(maxEntries);
    if (await _dirHasPartial(root, 0, maxDepth, budget)) return true;
  }
  return false;
}

Future<bool> _dirHasPartial(
  String dir,
  int depth,
  int maxDepth,
  _Budget budget,
) async {
  if (depth > maxDepth) return false;
  final subdirs = <String>[];
  try {
    await for (final entity in Directory(dir).list(followLinks: false)) {
      if (budget.remaining-- <= 0) return false;
      final path = entity.path;
      if (entity is Directory) {
        subdirs.add(path);
        continue;
      }
      if (isPartialDownloadEvidencePath(path)) return true;
    }
  } on FileSystemException {
    // Missing, unreadable, or permission-denied: no evidence from here.
    return false;
  }
  for (final subdir in subdirs) {
    if (await _dirHasPartial(subdir, depth + 1, maxDepth, budget)) return true;
    if (budget.remaining <= 0) return false;
  }
  return false;
}
