"""Record finished output files for a single download job across restarts."""

from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3

from grablytic_engine.logger import get_logger


log = get_logger("grablytic_engine.download_checkpoint")


class DownloadCheckpoint:
    def __init__(self, data_dir, output_dir, job_key):
        self.database = Path(data_dir) / "download_checkpoints.sqlite3"
        self.output_dir = Path(output_dir).resolve()
        self.job_key = job_key

    @classmethod
    def for_job(cls, data_dir, url, download_id, config, opts):
        output_dir = opts.get("paths", {}).get("home")
        if not data_dir or not output_dir:
            return None
        if not Path(data_dir).is_absolute() or not Path(output_dir).is_absolute():
            return None
        # An explicit fresh download can reuse a history ID. It needs a new
        # generation so its output is never mistaken for the previous job.
        if config.get("force_overwrite") and not config.get("recovery_generation"):
            return None
        identity = [download_id, url, config, output_dir, opts.get("outtmpl")]
        digest = hashlib.sha256(
            json.dumps(identity, sort_keys=True, default=str).encode()
        ).hexdigest()
        return cls(data_dir, output_dir, digest)

    def _fingerprint(self, filename):
        if not isinstance(filename, str):
            return None
        try:
            path = Path(filename).resolve(strict=True)
            if not path.is_relative_to(self.output_dir) or not path.is_file():
                return None
            if path.suffix.lower() in {".part", ".ytdl", ".aria2", ".tmp"}:
                return None
            stat = path.stat()
            if stat.st_size:
                return [str(path), stat.st_size, stat.st_mtime_ns]
        except (OSError, ValueError, RuntimeError):
            return None
        return None

    def record(self, media_id, filenames):
        """Record an item only when all selected outputs are present."""
        if not media_id or not filenames:
            return
        fingerprints = [self._fingerprint(filename) for filename in filenames]
        if any(item is None for item in fingerprints):
            return
        try:
            with closing(sqlite3.connect(self.database, timeout=2)) as db, db:
                db.execute(
                    "CREATE TABLE IF NOT EXISTS completed ("
                    "job TEXT NOT NULL, media TEXT NOT NULL, outputs TEXT NOT NULL, "
                    "PRIMARY KEY(job, media))"
                )
                db.execute(
                    "INSERT OR REPLACE INTO completed VALUES (?, ?, ?)",
                    (self.job_key, media_id, json.dumps(fingerprints)),
                )
        except sqlite3.Error as error:
            log.warn(f"Could not save download checkpoint ({type(error).__name__})")

    def recover(self, media_id):
        """Return current paths for a completed item, or None if unrecorded."""
        if not media_id or not self.database.is_file():
            return None
        try:
            with closing(sqlite3.connect(self.database, timeout=2)) as db:
                row = db.execute(
                    "SELECT outputs FROM completed WHERE job = ? AND media = ?",
                    (self.job_key, media_id),
                ).fetchone()
            if row is None:
                return None
            files = json.loads(row[0])
            if not isinstance(files, list) or not files:
                return None
            if not all(
                isinstance(item, list)
                and len(item) == 3
                and isinstance(item[0], str)
                and isinstance(item[1], int)
                and item[1] > 0
                and isinstance(item[2], int)
                for item in files
            ):
                return None
            # A moved or deleted output is still a completed transfer. Only
            # return paths that can safely be attached to the history record.
            return [item[0] for item in files if self._fingerprint(item[0]) == item]
        except (sqlite3.Error, ValueError, TypeError, IndexError):
            return None
        return None
