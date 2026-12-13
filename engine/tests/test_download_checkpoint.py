from pathlib import Path

from yt_dlp.utils import PostProcessingError

from grablytic_engine.download_checkpoint import DownloadCheckpoint
from grablytic_engine.ytdlp_network import GuardedYoutubeDL


def _job(tmp_path, config=None):
    output = tmp_path / "media"
    output.mkdir(exist_ok=True)
    opts = {
        "paths": {"home": str(output)},
        "outtmpl": {"default": "%(title)s.%(ext)s"},
        "format": "best",
        "quiet": True,
        "fixup": "never",
    }
    checkpoint = DownloadCheckpoint.for_job(
        tmp_path, "https://example.com/playlist", "job", config or {}, opts
    )
    return output, {**opts, "_grablytic_checkpoint": checkpoint}


def _download_item(ydl, video_id, title=None):
    return ydl.process_ie_result(
        {
            "id": video_id,
            "title": title or video_id,
            "extractor_key": "Generic",
            "formats": [
                {
                    "format_id": "source",
                    "ext": "mp4",
                    "url": f"https://example.com/{video_id}.mp4",
                }
            ],
        }
    )


def test_ytdlp_restores_completed_items_even_after_title_changes(tmp_path):
    calls = []

    class FixtureYoutubeDL(GuardedYoutubeDL):
        def dl(self, name, info, **_):
            calls.append(info["id"])
            Path(name).write_bytes(b"media")
            return True, True

    output, opts = _job(tmp_path)
    with FixtureYoutubeDL(opts) as ydl:
        _download_item(ydl, "finished")
    assert calls == ["finished"]

    # A new engine instance reloads the on-disk checkpoint. The next
    # unfinished playlist item still goes through the download pipeline.
    _, opts = _job(tmp_path)
    with FixtureYoutubeDL(opts) as ydl:
        _download_item(ydl, "finished", title="Updated source title")
        assert ydl.recovered_output == str(output / "finished.mp4")
        _download_item(ydl, "unfinished")
    assert calls == ["finished", "unfinished"]

    # Moving or removing a completed artifact must not start a new transfer
    # or put a stale file path into download history.
    (output / "finished.mp4").unlink()
    with FixtureYoutubeDL(opts) as ydl:
        _download_item(ydl, "finished")
        assert ydl.recovered_output is None
    assert calls == ["finished", "unfinished"]


def test_checkpoint_rejects_partials_and_replaced_files(tmp_path):
    output, opts = _job(tmp_path)
    checkpoint = opts["_grablytic_checkpoint"]
    partial = output / "clip.mp4.part"
    partial.write_bytes(b"partial")
    outside = tmp_path / "outside.mp4"
    outside.write_bytes(b"outside")
    checkpoint.record("item", [str(partial)])
    checkpoint.record("item", [str(outside)])
    assert checkpoint.recover("item") is None

    complete = output / "clip.mp4"
    complete.write_bytes(b"media")
    checkpoint.record("item", [str(complete)])
    assert checkpoint.recover("item") == [str(complete)]
    complete.write_bytes(b"replaced media")
    assert checkpoint.recover("item") == []


def test_ytdlp_does_not_checkpoint_files_after_postprocessing_failure(tmp_path):
    class BrokenPostprocessor(GuardedYoutubeDL):
        def dl(self, name, info, **_):
            Path(name).write_bytes(b"unfinished media")
            return True, True

        def post_process(self, *args, **kwargs):
            raise PostProcessingError("could not finish media")

    output, opts = _job(tmp_path)
    with BrokenPostprocessor({**opts, "ignoreerrors": True}) as ydl:
        _download_item(ydl, "unfinished")
    assert (output / "unfinished.mp4").is_file()
    assert opts["_grablytic_checkpoint"].recover("generic unfinished") is None


def test_fresh_downloads_do_not_reuse_old_job_checkpoints(tmp_path):
    output, first = _job(
        tmp_path, {"force_overwrite": True, "recovery_generation": "first"}
    )
    _, second = _job(
        tmp_path, {"force_overwrite": True, "recovery_generation": "second"}
    )
    complete = output / "clip.mp4"
    complete.write_bytes(b"media")
    first["_grablytic_checkpoint"].record("item", [str(complete)])
    assert second["_grablytic_checkpoint"].recover("item") is None
    _, unversioned = _job(tmp_path, {"force_overwrite": True})
    assert unversioned["_grablytic_checkpoint"] is None
