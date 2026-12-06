import os
import re
import time
import json
import threading


def _strip_part_suffix(path: str) -> str:
    """Remove one trailing '.part' only.

    str.replace() would strip EVERY occurrence, mangling names like
    'my.part.video.f137.part' into 'my.video.f137' and missing the
    sibling .info.json.
    """
    if path.endswith(".part"):
        return path[: -len(".part")]
    return path


# Strike store for resume attempts (attempts>=3). Keyed by
# realpath so renames/case variants cannot fork counters. Same-process
# lock discipline as the bootstrap manifest (single engine process).
_attempts_lock = threading.Lock()
_ATTEMPTS_FILENAME = "resume_attempts.json"
_DEFAULT_MAX_ATTEMPTS = 3
_DEFAULT_MAX_DEPTH = 4
_MAX_ALLOWED_DEPTH = 10
_DEFAULT_RESUME_LIMIT = 50
_MAX_RESUME_LIMIT = 500
_MAX_SCAN_FILES = 2000
_FRAG_PART_RE = re.compile(r"\.part-Frag\d+(?:\.part)?$")
# Largest .info.json sidecar the scan will parse. Playlist payloads run
# to several MB; the scan only needs the URL fields.
_MAX_INFOJSON_BYTES = 2 * 1024 * 1024


def _is_resumable_part_file(name: str) -> bool:
    """True for yt-dlp partial files (.part), excluding per-fragment temp chunks.

    Note on aria2c: yt-dlp's Aria2cFD passes `<file>.part` as `--out`, so
    aria2c creates `<file>.part` alongside `<file>.part.aria2`. A standalone
    `.aria2` file without its `.part` payload holds zero media bytes and is
    not resumable.
    """
    return name.endswith(".part") and not _FRAG_PART_RE.search(name)


def _attempts_path(cache_dir: str) -> str:
    """Return path to the resume-strike JSON file inside data_dir or cache_dir."""
    try:
        from grablytic_engine.paths import get_paths

        data_dir = get_paths().get("data_dir")
        if data_dir and os.path.isdir(data_dir):
            return os.path.join(data_dir, _ATTEMPTS_FILENAME)
    except Exception:
        pass
    return os.path.join(cache_dir, _ATTEMPTS_FILENAME)


def _load_attempts(cache_dir: str) -> dict:
    """Load persisted per-path resume attempt counts, or return an empty dict."""
    try:
        with open(_attempts_path(cache_dir), encoding="utf-8") as f:
            data = json.load(f)
            return data if isinstance(data, dict) else {}
    except (FileNotFoundError, json.JSONDecodeError, OSError, ValueError):
        return {}


def _save_attempts(cache_dir: str, attempts: dict) -> None:
    """Atomically write resume attempt counts via a temporary file."""
    path = _attempts_path(cache_dir)
    tmp = path + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(attempts, f)
        os.replace(tmp, path)
    except OSError:
        pass


def _is_strictly_contained(parent: str, child: str) -> bool:
    """Return True when `child` resolves strictly inside `parent`."""
    try:
        real_parent = os.path.realpath(parent)
        real_child = os.path.realpath(child)
    except (OSError, ValueError):
        return False
    if real_parent == real_child:
        return False
    try:
        return os.path.commonpath([real_parent, real_child]) == real_parent
    except (ValueError, OSError):
        return False


def _contained_path(cache_dir: str, filepath: str) -> str | None:
    """Realpath of filepath if inside cache_dir or allowed paths, else None."""
    try:
        real = os.path.realpath(filepath)
    except OSError:
        return None

    allowed_roots = [cache_dir]
    try:
        from grablytic_engine.paths import get_paths

        p = get_paths()
        for k in ("output_dir", "data_dir", "cache_dir"):
            v = p.get(k)
            if v and isinstance(v, str) and v not in allowed_roots:
                allowed_roots.append(v)
    except Exception:
        pass

    for root in allowed_roots:
        if root and os.path.isdir(root) and _is_strictly_contained(root, real):
            return real
    return None


def report_resume_attempt(cache_dir: str, filepath: str, success) -> dict:
    """Record the outcome of one resume try for filepath.

    success=True clears the strike count (file completed); falsy increments
    it. Paths escaping cache_dir are rejected. Never raises.
    """
    try:
        if not os.path.isdir(cache_dir):
            return {"success": False, "error_message": "Unknown cache dir"}
        real = _contained_path(cache_dir, filepath)
        if real is None:
            return {"success": False, "error_message": "Path escapes cache dir"}
        ok = (
            bool(success)
            if not isinstance(success, str)
            else success.strip().lower()
            in (
                "1",
                "true",
                "yes",
            )
        )
        with _attempts_lock:
            attempts = _load_attempts(cache_dir)
            if ok:
                attempts.pop(real, None)
                count = 0
            else:
                rec = attempts.get(real)
                count = (rec.get("attempts", 0) if isinstance(rec, dict) else 0) + 1
                attempts[real] = {"attempts": count, "updated": int(time.time())}
            _save_attempts(cache_dir, attempts)
        return {"success": True, "attempts": count}
    except Exception as exc:
        return {"success": False, "error_message": str(exc)[:200]}


def _iter_top_level_parts(cache_dir: str, cap: int, max_inspected: int):
    """Yield top-level resumable .part paths bounded by file and inspection caps."""
    try:
        entries = os.listdir(cache_dir)
    except OSError:
        return
    yielded = 0
    for inspected, entry in enumerate(entries, start=1):
        full_path = os.path.join(cache_dir, entry)
        if _is_resumable_part_file(entry) and os.path.isfile(full_path):
            yield full_path
            yielded += 1
            if yielded >= cap:
                return
        if inspected >= max_inspected:
            return


def _iter_part_files(
    cache_dir: str,
    recursive: bool,
    max_files: int | None = None,
    max_depth: int = _DEFAULT_MAX_DEPTH,
):
    """Yield .part file paths (top level, or walk bounded by depth and max files)."""
    cap = max_files if max_files is not None else _MAX_SCAN_FILES
    max_inspected = 5000
    if not recursive or max_depth <= 0:
        yield from _iter_top_level_parts(cache_dir, cap, max_inspected)
        return

    yielded = 0
    total_inspected = 0
    base_depth = cache_dir.rstrip(os.sep).count(os.sep)
    for root, _dirs, files in os.walk(cache_dir, followlinks=False):
        current_depth = root.rstrip(os.sep).count(os.sep) - base_depth
        if current_depth >= max_depth:
            _dirs.clear()
        for name in files:
            total_inspected += 1
            if _is_resumable_part_file(name):
                yield os.path.join(root, name)
                yielded += 1
                if yielded >= cap:
                    return
            if total_inspected >= max_inspected:
                return


def _clamp_int(value, default: int, minimum: int, maximum: int | None = None) -> int:
    """Parse `value` as int with fallback and clamp to `[minimum, maximum]`."""
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        parsed = default
    if maximum is not None:
        return max(minimum, min(parsed, maximum))
    return max(minimum, parsed)


def _resolve_info_json_path(filepath: str) -> str:
    """Find the most likely `.info.json` sidecar path for a `.part` download."""
    clean_stem = _strip_part_suffix(filepath)
    info_path = clean_stem + ".info.json"
    if os.path.exists(info_path):
        return info_path
    base, _ = os.path.splitext(clean_stem)
    info_path = base + ".info.json"
    if os.path.exists(info_path):
        return info_path
    # Split stream tag e.g. <title>.f137.mp4 -> <title>.info.json
    base_no_fmt = re.sub(r"\.f[a-zA-Z0-9_-]+(?=\.[^.]+$|$)", "", clean_stem)
    info_path = base_no_fmt + ".info.json"
    if os.path.exists(info_path):
        return info_path
    base_dir = os.path.dirname(filepath)
    base_name = os.path.splitext(os.path.basename(base_no_fmt))[0]
    return os.path.join(base_dir, base_name + ".info.json")


def _read_likely_url(filepath: str) -> str | None:
    """Read webpage/original/direct URL from a bounded `.info.json` sidecar."""
    info_path = _resolve_info_json_path(filepath)
    if not os.path.exists(info_path):
        return None
    # Size-cap before reading so large playlist .info.json files cannot OOM/ANR.
    try:
        if os.path.getsize(info_path) <= _MAX_INFOJSON_BYTES:
            with open(info_path, encoding="utf-8") as f:
                info_data = json.load(f)
                if isinstance(info_data, dict):
                    return (
                        info_data.get("webpage_url")
                        or info_data.get("original_url")
                        or info_data.get("url")
                    )
    except Exception:
        pass
    return None


def _build_candidate(
    filepath: str, now: float, max_age: int, strikes: dict, max_attempts: int
) -> dict | None:
    """Build one serialized resume-candidate record from disk state and strikes."""
    try:
        stat = os.stat(filepath)
    except OSError:
        return None
    age = now - stat.st_mtime
    try:
        real = os.path.realpath(filepath)
    except OSError:
        real = filepath
    rec = strikes.get(real)
    attempts = rec.get("attempts", 0) if isinstance(rec, dict) else 0
    return {
        "filename": os.path.basename(filepath),
        "filepath": filepath,
        "size_bytes": stat.st_size,
        "age_seconds": int(age),
        "likely_url": _read_likely_url(filepath),
        "expired": age > max_age,
        "attempts": attempts,
        "exhausted": attempts >= max_attempts,
        "has_aria2_control": os.path.exists(filepath + ".aria2"),
    }


def scan_resume_candidates(
    cache_dir: str,
    limit: int = 50,
    recursive: bool = True,
    max_attempts: int = _DEFAULT_MAX_ATTEMPTS,
    max_files: int | None = None,
    max_depth: int = _DEFAULT_MAX_DEPTH,
) -> dict:
    """Scan for interrupted (.part) downloads.

    Contract (Dart home_screen renders `expired` and `exhausted` rows
    distinctly and only offers resume for fresh, non-exhausted ones with a
    URL): expired entries are FLAGGED, never dropped. Freshest-first, capped
    at `limit` with `total`/`truncated` so the UI can say "showing 50 of 132".
    Walks up to `max_depth` subfolder levels (default 4, matching the Dart
    evidence probe). Each candidate also carries its strike `attempts`,
    `exhausted` (>= max_attempts failed resume tries via
    report_resume_attempt), and `has_aria2_control` (sibling `.part.aria2`).
    Additive keys only — older Dart builds ignore the extras.
    """
    if not os.path.isdir(cache_dir):
        return {"success": True, "candidates": [], "total": 0, "truncated": False}

    limit = _clamp_int(limit, _DEFAULT_RESUME_LIMIT, 1, _MAX_RESUME_LIMIT)
    max_attempts = _clamp_int(max_attempts, _DEFAULT_MAX_ATTEMPTS, 1)
    max_depth = _clamp_int(max_depth, _DEFAULT_MAX_DEPTH, 0, _MAX_ALLOWED_DEPTH)
    if not isinstance(recursive, bool):
        recursive = True

    now = time.time()
    max_age = 86400  # 24h
    with _attempts_lock:
        strikes = _load_attempts(cache_dir)

    file_cap = max_files if max_files is not None else _MAX_SCAN_FILES
    candidates = []
    for filepath in _iter_part_files(cache_dir, recursive, file_cap, max_depth):
        cand = _build_candidate(filepath, now, max_age, strikes, max_attempts)
        if cand is not None:
            candidates.append(cand)

    # Freshest first so a cap drops the stalest, never the newest. Expired
    # rows stay in the payload (flagged) while they fit — the UI decides.
    candidates.sort(key=lambda c: c["age_seconds"])
    total = len(candidates)
    truncated = total > limit
    return {
        "success": True,
        "candidates": candidates[:limit],
        "total": total,
        "truncated": truncated,
    }
