import sys

import pytest
from yt_dlp.downloader import external
from yt_dlp.postprocessor import ffmpeg

from grablytic_engine import downloader


@pytest.mark.parametrize("module", [external, ffmpeg])
def test_cancelling_kills_only_the_owned_child_process(module):
    cancelled = downloader.DownloadCancelEvent()
    other = downloader.DownloadCancelEvent()
    command = [sys.executable, "-c", "import time; time.sleep(60)"]
    downloader._set_current_cancel_event(other)
    try:
        with module.Popen(command) as other_process:
            try:
                downloader._set_current_cancel_event(cancelled)
                with (
                    pytest.raises(KeyboardInterrupt),
                    module.Popen(command) as cancelled_process,
                ):
                    cancelled.set()
                    cancelled_process.wait(timeout=3)
                    assert other_process.poll() is None
            finally:
                other_process.kill()
                other_process.wait(timeout=3)
    finally:
        downloader._set_current_cancel_event(None)
