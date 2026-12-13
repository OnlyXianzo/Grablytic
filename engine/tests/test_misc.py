import os
import json
import tempfile
from grablytic_engine.resume import scan_resume_candidates
from grablytic_engine.site_profiles import (
    load_site_profiles,
    load_profiles_from_disk,
    save_profiles_to_disk,
)
from grablytic_engine.po_token import generate_po_token
from grablytic_engine.bootstrap import bootstrap, _detect_js_runtime
from grablytic_engine.paths import set_paths, _paths


class TestScanResumeCandidates:
    @staticmethod
    def test_empty_cache_dir():
        with tempfile.TemporaryDirectory() as tmpdir:
            result = scan_resume_candidates(tmpdir)
            assert result["success"] is True
            assert result["candidates"] == []

    @staticmethod
    def test_nonexistent_dir():
        result = scan_resume_candidates("/nonexistent/path/12345")
        assert result["success"] is True
        assert result["candidates"] == []

    @staticmethod
    def test_ignores_non_part_files():
        with tempfile.TemporaryDirectory() as tmpdir:
            open(os.path.join(tmpdir, "video.mp4"), "w").close()
            result = scan_resume_candidates(tmpdir)
            assert len(result["candidates"]) == 0

    @staticmethod
    def test_detects_part_file():
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "video.f137.part")
            open(path, "w").close()
            result = scan_resume_candidates(tmpdir)
            assert len(result["candidates"]) == 1
            assert result["candidates"][0]["filename"] == "video.f137.part"
            assert result["candidates"][0]["size_bytes"] == 0

    @staticmethod
    def test_marks_expired_files():
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "old.part")
            with open(path, "w") as f:
                f.write("data")
            old_mtime = 1000  # way in the past
            os.utime(path, (old_mtime, old_mtime))
            result = scan_resume_candidates(tmpdir)
            assert len(result["candidates"]) == 1
            assert result["candidates"][0]["expired"] is True

    @staticmethod
    def test_recovers_likely_url_from_info_json():
        with tempfile.TemporaryDirectory() as tmpdir:
            part_path = os.path.join(tmpdir, "video.mp4.part")
            info_path = os.path.join(tmpdir, "video.mp4.info.json")
            open(part_path, "w").close()
            with open(info_path, "w", encoding="utf-8") as f:
                json.dump({"webpage_url": "https://youtube.com/watch?v=dQw4w9WgXcQ"}, f)
            result = scan_resume_candidates(tmpdir)
            assert len(result["candidates"]) == 1
            assert (
                result["candidates"][0]["likely_url"]
                == "https://youtube.com/watch?v=dQw4w9WgXcQ"
            )

    @staticmethod
    def test_recovers_url_when_part_appears_mid_filename():
        # Regression: str.replace(".part", "") stripped EVERY occurrence,
        # so "my.part.video.f137.part" looked up "my.video.f137.info.json".
        with tempfile.TemporaryDirectory() as tmpdir:
            part_path = os.path.join(tmpdir, "my.part.video.f137.part")
            info_path = os.path.join(tmpdir, "my.part.video.f137.info.json")
            open(part_path, "w").close()
            with open(info_path, "w", encoding="utf-8") as f:
                json.dump({"webpage_url": "https://youtube.com/watch?v=abc123"}, f)
            result = scan_resume_candidates(tmpdir)
            assert len(result["candidates"]) == 1
            assert (
                result["candidates"][0]["likely_url"]
                == "https://youtube.com/watch?v=abc123"
            )

    @staticmethod
    def test_clamps_limit_and_bounds_scanning():
        with tempfile.TemporaryDirectory() as tmpdir:
            for i in range(5):
                open(os.path.join(tmpdir, f"video{i}.part"), "w").close()
            # Negative limit clamped to 1
            res_neg = scan_resume_candidates(tmpdir, limit=-5)
            assert len(res_neg["candidates"]) == 1
            # Huge limit clamped without crashing
            res_huge = scan_resume_candidates(tmpdir, limit=999999)
            assert len(res_huge["candidates"]) == 5

    @staticmethod
    def test_bounds_file_traversal(monkeypatch):
        import grablytic_engine.resume as resume_mod

        monkeypatch.setattr(resume_mod, "_MAX_SCAN_FILES", 3)
        with tempfile.TemporaryDirectory() as tmpdir:
            for i in range(10):
                open(os.path.join(tmpdir, f"v{i}.part"), "w").close()
            res = scan_resume_candidates(tmpdir, limit=50)
            assert len(res["candidates"]) == 3

    @staticmethod
    def test_recovers_url_for_fragment_style_names():
        with tempfile.TemporaryDirectory() as tmpdir:
            part_path = os.path.join(tmpdir, "video.f302.mp4.part")
            info_path = os.path.join(tmpdir, "video.f302.mp4.info.json")
            open(part_path, "w").close()
            with open(info_path, "w", encoding="utf-8") as f:
                json.dump({"url": "https://youtube.com/watch?v=frag9"}, f)
            result = scan_resume_candidates(tmpdir)
            assert len(result["candidates"]) == 1
            assert (
                result["candidates"][0]["likely_url"]
                == "https://youtube.com/watch?v=frag9"
            )

    @staticmethod
    def test_caps_candidates_at_limit_freshest_first():
        import time as _time

        with tempfile.TemporaryDirectory() as tmpdir:
            base = int(_time.time()) - 1000
            for i in range(55):
                path = os.path.join(tmpdir, f"v{i:03d}.mp4.part")
                open(path, "w").close()
                os.utime(path, (base + i, base + i))
            result = scan_resume_candidates(tmpdir)
            assert result["total"] == 55
            assert result["truncated"] is True
            assert len(result["candidates"]) == 50
            # Freshest first: v054 newest, v005 oldest kept.
            assert result["candidates"][0]["filename"] == "v054.mp4.part"
            assert result["candidates"][-1]["filename"] == "v005.mp4.part"

    @staticmethod
    def test_no_truncation_under_limit_reports_totals():
        with tempfile.TemporaryDirectory() as tmpdir:
            open(os.path.join(tmpdir, "a.part"), "w").close()
            result = scan_resume_candidates(tmpdir)
            assert result["total"] == 1
            assert result["truncated"] is False
            assert len(result["candidates"]) == 1

    @staticmethod
    def test_expired_flags_survive_scan():
        # The UI renders expired rows distinctly; the scan must keep
        # flagging, never silently drop.
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "old.part")
            with open(path, "w") as f:
                f.write("data")
            os.utime(path, (1000, 1000))
            result = scan_resume_candidates(tmpdir)
            assert result["candidates"][0]["expired"] is True
            assert result["total"] == 1

    @staticmethod
    def test_finds_part_files_in_subdirectories():
        import grablytic_engine.resume as resume_mod

        with tempfile.TemporaryDirectory() as tmpdir:
            nested = os.path.join(tmpdir, "frags", "session1")
            os.makedirs(nested)
            open(os.path.join(tmpdir, "top.part"), "w").close()
            open(os.path.join(nested, "deep.part"), "w").close()
            result = resume_mod.scan_resume_candidates(tmpdir)
            names = {c["filename"] for c in result["candidates"]}
            assert names == {"top.part", "deep.part"}
            assert result["total"] == 2

    @staticmethod
    def test_recursive_walk_can_be_disabled():
        import grablytic_engine.resume as resume_mod

        with tempfile.TemporaryDirectory() as tmpdir:
            nested = os.path.join(tmpdir, "sub")
            os.makedirs(nested)
            open(os.path.join(nested, "deep.part"), "w").close()
            result = resume_mod.scan_resume_candidates(tmpdir, recursive=False)
            assert result["total"] == 0

    @staticmethod
    def test_failed_attempts_mark_exhausted_at_three():
        import grablytic_engine.resume as resume_mod

        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "flaky.part")
            open(path, "w").close()
            for _ in range(2):
                r = resume_mod.report_resume_attempt(tmpdir, path, False)
                assert r["success"] is True
            result = resume_mod.scan_resume_candidates(tmpdir)
            assert result["candidates"][0]["attempts"] == 2
            assert result["candidates"][0]["exhausted"] is False
            resume_mod.report_resume_attempt(tmpdir, path, False)
            result = resume_mod.scan_resume_candidates(tmpdir)
            assert result["candidates"][0]["attempts"] == 3
            assert result["candidates"][0]["exhausted"] is True

    @staticmethod
    def test_successful_attempt_clears_strike_count():
        import grablytic_engine.resume as resume_mod

        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "ok.part")
            open(path, "w").close()
            resume_mod.report_resume_attempt(tmpdir, path, False)
            r = resume_mod.report_resume_attempt(tmpdir, path, True)
            assert r["success"] is True
            assert r["attempts"] == 0
            result = resume_mod.scan_resume_candidates(tmpdir)
            assert result["candidates"][0]["attempts"] == 0
            assert result["candidates"][0]["exhausted"] is False

    @staticmethod
    def test_attempt_report_rejects_paths_outside_cache():
        import grablytic_engine.resume as resume_mod

        with tempfile.TemporaryDirectory() as tmpdir:
            r = resume_mod.report_resume_attempt(tmpdir, "/etc/passwd", False)
            assert r["success"] is False

    @staticmethod
    def test_depth_four_scan_matches_evidence_probe_and_stops_at_five():
        with tempfile.TemporaryDirectory() as tmpdir:
            depth4 = os.path.join(tmpdir, "d0", "d1", "d2", "d3")
            depth5 = os.path.join(depth4, "d4")
            os.makedirs(depth5)
            open(os.path.join(depth4, "depth4.part"), "w").close()
            open(os.path.join(depth5, "depth5.part"), "w").close()
            result = scan_resume_candidates(tmpdir)
            names = {c["filename"] for c in result["candidates"]}
            assert names == {"depth4.part"}
            assert result["total"] == 1

    @staticmethod
    def test_ignores_standalone_aria2_and_fragment_chunks_while_flagging_companion_aria2():
        with tempfile.TemporaryDirectory() as tmpdir:
            open(os.path.join(tmpdir, "standalone.mp4.aria2"), "w").close()
            open(os.path.join(tmpdir, "clip.mp4.part-Frag3.part"), "w").close()
            real_part = os.path.join(tmpdir, "real.mp4.part")
            open(real_part, "w").close()
            open(real_part + ".aria2", "w").close()
            result = scan_resume_candidates(tmpdir)
            assert result["total"] == 1
            cand = result["candidates"][0]
            assert cand["filename"] == "real.mp4.part"
            assert cand["has_aria2_control"] is True

    @staticmethod
    def test_depth_zero_ignores_directory_named_dot_part():
        with tempfile.TemporaryDirectory() as tmpdir:
            os.makedirs(os.path.join(tmpdir, "archive.part"))
            open(os.path.join(tmpdir, "real.mp4.part"), "w").close()
            result = scan_resume_candidates(tmpdir, max_depth=0)
            assert result["total"] == 1
            assert result["candidates"][0]["filename"] == "real.mp4.part"


class TestSiteProfiles:
    @staticmethod
    def test_load_default_profiles():
        profiles = load_site_profiles()
        assert "YouTube 1080p" in profiles
        assert "YouTube 4K" in profiles
        assert "Podcast Audio" in profiles
        assert "Lossless FLAC" in profiles
        assert "Opus Compact" in profiles
        assert "Twitter/X Video" in profiles

    @staticmethod
    def test_youtube_1080p_format():
        profiles = load_site_profiles()
        cfg = profiles["YouTube 1080p"]
        assert "1080" in cfg["format_code"]
        assert cfg["container"] == "mp4"

    @staticmethod
    def test_youtube_4k_format():
        profiles = load_site_profiles()
        cfg = profiles["YouTube 4K"]
        assert "2160" in cfg["format_code"]
        assert cfg["container"] == "mkv"

    @staticmethod
    def test_save_and_load_from_disk():
        profiles = {"Custom": {"format_code": "best", "container": "mp4"}}
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "profiles.json")
            save_profiles_to_disk(profiles, path)
            loaded = load_profiles_from_disk(path)
            assert loaded == profiles

    @staticmethod
    def test_load_from_disk_missing_file():
        result = load_profiles_from_disk("/nonexistent/profiles.json")
        assert result == {}


class TestGeneratePoToken:
    @staticmethod
    def test_returns_none():
        assert generate_po_token("https://youtube.com/watch?v=abc") is None


class TestBootstrap:
    @staticmethod
    def test_returns_error_when_not_initialized():
        _paths["data_dir"] = None
        result = bootstrap()
        assert result["success"] is False
        assert result["error_type"] == "ERROR_BOOTSTRAP_FAILED"

    @staticmethod
    def test_returns_success_when_initialized(tmp_path, monkeypatch):
        import shutil
        import sys

        bootstrap_mod = sys.modules["grablytic_engine.bootstrap"]
        # Offline proof: any network attempt fails the test.
        monkeypatch.setattr(
            bootstrap_mod,
            "_resolve_latest_release",
            lambda repo: (_ for _ in ()).throw(AssertionError("network used!")),
        )
        monkeypatch.setattr(shutil, "which", lambda *args, **kwargs: None)
        set_paths(
            data_dir=str(tmp_path / "data"),
            output_dir=str(tmp_path / "output"),
            ffmpeg_path=None,
            cache_dir=str(tmp_path / "cache"),
        )
        result = bootstrap_mod.bootstrap()
        assert result["success"] is True
        assert "yt_dlp_version" in result
        assert "js_runtime" in result
        assert result["contract_version"] == 1
        assert result["contract_version_string"] == "1.1"
        # Nothing bundled and no network: honestly reported missing.
        assert result["ffmpeg_ok"] is False
        assert "ffmpeg" in result["update_components"]

    @staticmethod
    def test_detect_js_runtime_default_none():
        result = _detect_js_runtime()
        assert result["name"] in ("quickjs", "deno", "none")

    @staticmethod
    def test_download_and_extract_binary_zip(monkeypatch):
        import io
        import zipfile
        import hashlib
        import tempfile
        import sys
        from grablytic_engine.bootstrap import _download_and_extract_binary

        bootstrap_mod = sys.modules["grablytic_engine.bootstrap"]

        zip_buffer = io.BytesIO()
        with zipfile.ZipFile(zip_buffer, "w") as z:
            z.writestr("ffmpeg", "dummy_ffmpeg_content")
        zip_bytes = zip_buffer.getvalue()
        zip_sha = hashlib.sha256(zip_bytes).hexdigest()

        class MockResponse:
            def __init__(self, data):
                self.data = data
                self.read_done = False

            def read(self, *args, **kwargs):
                if self.read_done:
                    return b""
                self.read_done = True
                return self.data

            def __enter__(self):
                return self

            def __exit__(self, exc_type, exc_val, exc_tb):
                pass

        monkeypatch.setattr(
            bootstrap_mod,
            "_open_https_request",
            lambda req, timeout=None: MockResponse(zip_bytes),
        )

        with tempfile.TemporaryDirectory() as tmpdir:
            dest_path = os.path.join(tmpdir, "bin", "ffmpeg")
            _download_and_extract_binary(
                "https://example.com/ffmpeg.zip", zip_sha, dest_path, tmpdir
            )

            assert os.path.exists(dest_path)
            with open(dest_path, "r") as f:
                assert f.read() == "dummy_ffmpeg_content"

    @staticmethod
    def test_download_and_extract_binary_tar(monkeypatch):
        import io
        import tarfile
        import hashlib
        import tempfile
        import sys
        from grablytic_engine.bootstrap import _download_and_extract_binary

        bootstrap_mod = sys.modules["grablytic_engine.bootstrap"]

        tar_buffer = io.BytesIO()
        with tarfile.open(fileobj=tar_buffer, mode="w:gz") as t:
            tar_info = tarfile.TarInfo(name="ffmpeg")
            tar_info.size = len("dummy_ffmpeg_tar_content")
            t.addfile(tar_info, io.BytesIO(b"dummy_ffmpeg_tar_content"))
        tar_bytes = tar_buffer.getvalue()
        tar_sha = hashlib.sha256(tar_bytes).hexdigest()

        class MockResponse:
            def __init__(self, data):
                self.data = data
                self.read_done = False

            def read(self, *args, **kwargs):
                if self.read_done:
                    return b""
                self.read_done = True
                return self.data

            def __enter__(self):
                return self

            @staticmethod
            def __exit__(exc_type, exc_val, exc_tb):
                pass

        monkeypatch.setattr(
            bootstrap_mod,
            "_open_https_request",
            lambda req, timeout=None: MockResponse(tar_bytes),
        )

        with tempfile.TemporaryDirectory() as tmpdir:
            dest_path = os.path.join(tmpdir, "bin", "ffmpeg")
            _download_and_extract_binary(
                "https://example.com/ffmpeg.tar.gz", tar_sha, dest_path, tmpdir
            )

            assert os.path.exists(dest_path)
            with open(dest_path, "r") as f:
                assert f.read() == "dummy_ffmpeg_tar_content"

    @staticmethod
    def test_set_update_channel():
        from grablytic_engine.paths import set_update_channel, get_paths

        res = set_update_channel("nightly")
        assert res == {"success": True}
        assert get_paths()["update_channel"] == "nightly"

    @staticmethod
    def test_update_check(tmp_path, monkeypatch):
        import sys
        from grablytic_engine.bootstrap import update_check
        from grablytic_engine.paths import set_paths

        bootstrap_mod = sys.modules["grablytic_engine.bootstrap"]
        monkeypatch.setattr(
            bootstrap_mod,
            "_resolve_latest_release",
            lambda repo: (_ for _ in ()).throw(AssertionError("network used!")),
        )
        set_paths(
            data_dir=str(tmp_path / "data"),
            output_dir=str(tmp_path / "output"),
            ffmpeg_path=None,
            cache_dir=str(tmp_path / "cache"),
        )
        res = update_check()
        assert res["success"] is True
        assert "yt_dlp_current" in res
        assert "yt_dlp_latest" in res
        assert "binaries" in res
        assert "updates_queued" in res
        # No manifest reachable and no local binaries: nothing queued.
        assert res["updates_queued"] == []

    @staticmethod
    def test_bootstrap_github_binary_missing_sha256(tmp_path, monkeypatch):
        import shutil
        import sys
        from grablytic_engine.bootstrap import _bootstrap_github_binary

        bootstrap_mod = sys.modules["grablytic_engine.bootstrap"]

        # Mock resolve_latest_release to return an asset but no sha256 checksum asset
        monkeypatch.setattr(
            bootstrap_mod,
            "_resolve_latest_release",
            lambda repo: {
                "tag_name": "v1.0.0",
                "assets": [
                    {
                        "name": "ffmpeg-linux.tar.gz",
                        "browser_download_url": "https://example.com/ffmpeg-linux.tar.gz",
                    }
                ],
            },
        )

        # Ensure dest_path does not exist and is not on system path
        monkeypatch.setattr(shutil, "which", lambda name: None)

        dest_path = str(tmp_path / "does_not_exist_ffmpeg")
        if os.path.exists(dest_path):
            os.remove(dest_path)

        res = _bootstrap_github_binary(
            "ffmpeg", "foo/bar", "linux", dest_path, str(tmp_path / "cache")
        )
        assert res == (False, None)

    def test_bootstrap_github_binary_checksums_sha256_fallback(
        self, tmp_path, monkeypatch
    ):
        import shutil
        import sys
        from grablytic_engine.bootstrap import _bootstrap_github_binary

        bootstrap_mod = sys.modules["grablytic_engine.bootstrap"]

        monkeypatch.setattr(
            bootstrap_mod,
            "_resolve_latest_release",
            lambda repo: {
                "tag_name": "v1.0.0",
                "assets": [
                    {
                        "name": "ffmpeg-linux.tar.gz",
                        "browser_download_url": "https://example.com/ffmpeg-linux.tar.gz",
                    },
                    {
                        "name": "checksums.sha256",
                        "browser_download_url": "https://example.com/checksums.sha256",
                    },
                ],
            },
        )

        class MockResponse:
            def __init__(self, content):
                self.content = content

            def read(self):
                return self.content

            def __enter__(self):
                return self

            def __exit__(self, exc_type, exc_val, exc_tb):
                pass

        def mock_urlopen(req, timeout=None):
            url = req.full_url if hasattr(req, "full_url") else req
            if "checksums.sha256" in url:
                return MockResponse(
                    b"cd28922d804b0f4285472c09c071319cc8a75015252ca40fb7e4c5277d43ebba  ffmpeg-linux.tar.gz"
                )
            raise ValueError(f"Unexpected url {url}")

        monkeypatch.setattr(bootstrap_mod, "_open_https_request", mock_urlopen)
        monkeypatch.setattr(
            bootstrap_mod,
            "_download_and_extract_binary",
            lambda url, sha, dest, cache: open(dest, "w").close(),
        )
        monkeypatch.setattr(shutil, "which", lambda name: None)

        dest_path = str(tmp_path / "test_checksum_fallback_ffmpeg")
        if os.path.exists(dest_path):
            os.remove(dest_path)

        res = _bootstrap_github_binary(
            "ffmpeg", "foo/bar", "linux", dest_path, str(tmp_path / "cache")
        )
        assert res[0] is True
        assert res[1] == "1.0.0"

        if os.path.exists(dest_path):
            os.remove(dest_path)

    @staticmethod
    def test_downloader_ffmpeg_guard(monkeypatch):
        import queue
        from grablytic_engine.downloader import download_thread
        import grablytic_engine.paths

        old_ffmpeg = grablytic_engine.paths._paths.get("ffmpeg_path")
        grablytic_engine.paths._paths["ffmpeg_path"] = (
            "/tmp/nonexistent_ffmpeg_path_12345"
        )

        import shutil

        monkeypatch.setattr(shutil, "which", lambda name: None)

        res_q = queue.Queue()
        download_thread(
            url="https://youtube.com/watch?v=dQw4w9WgXcQ",
            download_id="test_guard_id",
            result_queue=res_q,
        )

        result = res_q.get()
        assert result["success"] is False
        assert result["error_type"] == "ERROR_FFMPEG_MISSING"
        assert "FFmpeg binary is missing" in result["error_message"]

        if old_ffmpeg:
            grablytic_engine.paths._paths["ffmpeg_path"] = old_ffmpeg
        else:
            grablytic_engine.paths._paths.pop("ffmpeg_path", None)
