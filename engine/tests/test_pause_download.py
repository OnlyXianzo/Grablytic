import http.server
import json
import logging
import queue
import threading

import pytest
from yt_dlp import YoutubeDL

from grablytic_engine import downloader
from grablytic_engine.__main__ import _dispatch_method, _result_event
from grablytic_engine.hooks import build_progress_hook


@pytest.mark.unit
def test_pause_and_resume_native_http_reuses_partial_bytes(tmp_path, monkeypatch):
    payload = bytes(range(256)) * 2048
    offsets = []
    destination = tmp_path / "clip.mp4"
    partial = tmp_path / "clip.mp4.part"
    state = {"requested": False}
    download_id = "pause-http"

    terminal = queue.Queue()

    class Callback:
        @staticmethod
        def onEvent(payload):
            event = json.loads(payload)
            if event.get("event") in {"paused", "finished", "cancelled", "error"}:
                terminal.put(event)

    callback = Callback()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            byte_range = self.headers.get("Range")
            offset = (
                int(byte_range.removeprefix("bytes=").split("-", 1)[0])
                if byte_range
                else 0
            )
            offsets.append(offset)
            self.send_response(206 if byte_range else 200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(payload) - offset))
            if byte_range:
                self.send_header(
                    "Content-Range", f"bytes {offset}-{len(payload) - 1}/{len(payload)}"
                )
            self.end_headers()
            try:
                self.wfile.write(payload[offset:])
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, fmt, *args):
            logging.getLogger(__name__).debug(
                "%s: " + fmt, self.address_string(), *args
            )

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        url = f"http://127.0.0.1:{server.server_port}/clip.mp4"

        class FixtureYoutubeDL(YoutubeDL):
            def download(self, _urls):
                self.process_info(
                    {
                        "id": "clip",
                        "title": "clip",
                        "ext": "mp4",
                        "protocol": "http",
                        "url": url,
                        "format": "http",
                        "format_id": "http",
                    }
                )

        def options(_url, _id, _config, _network, progress, _result, _callback):
            report = build_progress_hook(progress, download_id)

            def progress_hook(event):
                report(event)
                if event.get("pause_available") and not state["requested"]:
                    state["reply"] = _dispatch_method(
                        "download/pause", {"download_id": download_id}
                    )
                    state["requested"] = True

            return {
                "outtmpl": str(destination),
                "continuedl": True,
                "quiet": True,
                "noprogress": True,
                "proxy": "",
                "progress_hooks": [progress_hook],
            }

        monkeypatch.setattr(downloader, "YoutubeDL", FixtureYoutubeDL)
        monkeypatch.setattr(downloader, "_build_download_options", options)
        monkeypatch.setattr(
            downloader,
            "_start_download_preflight",
            lambda _id, candidate: None if candidate == url else {"success": False},
        )
        try:
            assert downloader.start_download(url, download_id, event_callback=callback)[
                "success"
            ]
            first = downloader._active_downloads[download_id]
            result = terminal.get(timeout=10)
            assert state["reply"]["pausing"]
            assert result["event"] == "paused"
            assert first["finished_at"] is not None
            first["thread"].join(timeout=5)
            offset = partial.stat().st_size
            assert 0 < offset < len(payload)
            assert result["downloaded_bytes"] == offset
            assert not destination.exists()

            assert downloader.start_download(url, download_id, event_callback=callback)[
                "success"
            ]
            second = downloader._active_downloads[download_id]
            result = terminal.get(timeout=10)
            second["thread"].join(timeout=5)
            assert result["event"] == "finished"
            assert offset in offsets
            assert destination.read_bytes() == payload
            assert not partial.exists()
        finally:
            server.shutdown()
            thread.join(timeout=5)
            with downloader._downloads_lock:
                downloader._active_downloads.pop(download_id, None)


@pytest.mark.unit
def test_pause_unavailable_without_a_transfer_checkpoint(monkeypatch):
    cancel = threading.Event()
    slot = {"cancel_event": cancel}
    monkeypatch.setitem(downloader._active_downloads, "external", slot)
    progress = {
        "status": "downloading",
        "tmpfilename": "clip.mp4.part",
        "info_dict": {"protocol": "https"},
    }
    downloader._check_transfer_pause(
        "external", progress, {"external_downloader": "aria2c"}, cancel
    )
    assert not progress["pause_available"]
    assert (
        downloader.pause_download("external")["error_type"] == "ERROR_PAUSE_UNAVAILABLE"
    )
    assert not cancel.is_set()


@pytest.mark.unit
def test_desktop_pause_event_keeps_checkpoint():
    result = {
        "success": False,
        "paused": True,
        "downloaded_bytes": 30,
        "total_bytes": 90,
    }
    assert _result_event("job", result) == {
        "type": "event",
        "event": "paused",
        "download_id": "job",
        "downloaded_bytes": 30,
        "total_bytes": 90,
    }
