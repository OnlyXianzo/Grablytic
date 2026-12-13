from grablytic_engine.playlist import detect_channel, detect_playlist


class TestDetectPlaylist:
    @staticmethod
    def test_youtube_playlist_list_param():
        assert detect_playlist("https://youtube.com/watch?v=abc&list=PLxyz") is True

    @staticmethod
    def test_youtube_playlist_path():
        assert detect_playlist("https://youtube.com/playlist?list=PLxyz") is True

    @staticmethod
    def test_youtube_channel():
        # A channel is NOT a playlist: it is a stream of every video the
        # channel has ever posted.
        assert detect_playlist("https://youtube.com/channel/UCxyz") is False
        assert detect_channel("https://youtube.com/channel/UCxyz") is True

    @staticmethod
    def test_youtube_custom_url():
        assert detect_playlist("https://youtube.com/c/ChannelName") is False
        assert detect_channel("https://youtube.com/c/ChannelName") is True

    @staticmethod
    def test_youtube_handle():
        assert detect_playlist("https://youtube.com/@ChannelName") is False
        assert detect_channel("https://youtube.com/@ChannelName") is True

    @staticmethod
    def test_youtube_user():
        assert detect_playlist("https://youtube.com/user/username") is False
        assert detect_channel("https://youtube.com/user/username") is True

    @staticmethod
    def test_single_video_not_playlist():
        assert detect_playlist("https://youtube.com/watch?v=dQw4w9WgXcQ") is False

    @staticmethod
    def test_shortened_url_not_playlist():
        assert detect_playlist("https://youtu.be/dQw4w9WgXcQ") is False

    @staticmethod
    def test_twitter_url_not_playlist():
        assert detect_playlist("https://twitter.com/username/status/123") is False

    @staticmethod
    def test_generic_url_not_playlist():
        assert detect_playlist("https://example.com/video.mp4") is False

    @staticmethod
    def test_sets_url():
        assert detect_playlist("https://example.com/sets/abc") is True


class TestGetPlaylistInfo:
    @staticmethod
    def test_generator_entries_and_none_filtering(monkeypatch):
        from grablytic_engine.playlist import get_playlist_info
        import grablytic_engine.playlist as pl_mod

        def sample_generator():
            yield {"title": "Song 1", "url": "dQw4w9WgXcQ", "duration": 180}
            yield None  # Deleted/blocked video yielded by yt-dlp
            yield "not-a-dict"  # Malformed item
            yield {"title": "[Deleted video]", "url": "https://example.com/v2"}
            yield {"title": "Song 3", "webpage_url": "https://youtube.com/watch?v=123"}

        class MockYDL:
            def __init__(self, opts):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *args):
                pass

            @staticmethod
            def extract_info(url, download=False):
                return {
                    "_type": "playlist",
                    "title": "My Test Playlist",
                    "entries": sample_generator(),
                }

        monkeypatch.setattr(pl_mod, "YoutubeDL", MockYDL)

        res = get_playlist_info("https://youtube.com/playlist?list=test")
        assert res["success"] is True
        assert res["title"] == "My Test Playlist"
        assert res["count"] == 3  # The 3 valid dict entries
        # Test that raw video ID was expanded
        assert res["entries"][0]["url"] == "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        assert res["entries"][0]["title"] == "Song 1"
        # Test deleted video
        assert res["entries"][1]["title"] == "[Deleted video]"
        # Test webpage_url
        assert res["entries"][2]["url"] == "https://youtube.com/watch?v=123"

    @staticmethod
    def test_thumbnail_and_playlist_index_handling(monkeypatch):
        from grablytic_engine.playlist import get_playlist_info
        import grablytic_engine.playlist as pl_mod

        def sample_generator():
            yield {
                "title": "Item 1",
                "url": "https://example.com/1",
                "playlist_index": 5,
                "thumbnails": [
                    {"url": "https://example.com/small.jpg"},
                    {"url": "https://example.com/large.jpg"},
                ],
            }
            yield {
                "title": "Item 2",
                "url": "https://example.com/2",
                "thumbnail": "https://example.com/direct.jpg",
            }

        class MockYDL:
            def __init__(self, opts):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *args):
                pass

            @staticmethod
            def extract_info(url, download=False):
                return {
                    "_type": "playlist",
                    "title": "Index Test",
                    "entries": sample_generator(),
                }

        monkeypatch.setattr(pl_mod, "YoutubeDL", MockYDL)

        res = get_playlist_info("https://youtube.com/playlist?list=test")
        assert res["success"] is True
        # Explicit playlist_index is preserved
        assert res["entries"][0]["index"] == 5
        # Fallback to last entry in thumbnails list
        assert res["entries"][0]["thumbnail_url"] == "https://example.com/large.jpg"
        # Sequential index when playlist_index is missing
        assert res["entries"][1]["index"] == 2
        assert res["entries"][1]["thumbnail_url"] == "https://example.com/direct.jpg"


class TestBuildPlaylistItems:
    @staticmethod
    def test_passthrough_is_1_based():
        # yt-dlp playlist_items is 1-indexed (PlaylistEntries[1:10] => 0..9),
        # matching the `index` values get_playlist_info reports — no 0→1
        # adjustment. "2,4,7" must download exactly the 2nd/4th/7th entries.
        from grablytic_engine.playlist import build_playlist_items

        assert build_playlist_items([2, 4, 7]) == "2,4,7"

    @staticmethod
    def test_produced_string_round_trips_through_ytdlp_parser():
        # The built string must select exactly the requested entries when
        # yt-dlp itself parses it (guards 0-vs-1-index regressions).
        from yt_dlp.utils import PlaylistEntries
        from grablytic_engine.playlist import build_playlist_items

        spec = build_playlist_items([1, 3, 5])
        kinds = list(PlaylistEntries.parse_playlist_items(spec))
        assert kinds == [1, 3, 5]

    @staticmethod
    def test_dedupes_keeps_order():
        from grablytic_engine.playlist import build_playlist_items

        assert build_playlist_items([3, 1, 3, 2]) == "3,1,2"

    @staticmethod
    def test_empty_returns_empty():
        from grablytic_engine.playlist import build_playlist_items

        assert build_playlist_items([]) == ""

    @staticmethod
    def test_invalid_indices_raise():
        import pytest
        from grablytic_engine.playlist import build_playlist_items

        for bad in (0, -2, "abc", None, 2.5):
            with pytest.raises(ValueError):
                build_playlist_items([1, bad])

    @staticmethod
    def test_unavailable_entries_are_marked(monkeypatch):
        from grablytic_engine.playlist import get_playlist_info
        import grablytic_engine.playlist as pl_mod

        def sample_generator():
            yield {"title": "Good video", "url": "https://example.com/1"}
            yield {"title": "[Deleted video]", "url": "https://example.com/2"}
            yield {"title": "[Private video]", "url": "https://example.com/3"}
            yield {"url": "https://example.com/4"}  # no title at all
            yield {
                "title": "Gone",
                "url": "https://example.com/5",
                "availability": "private",
            }

        class MockYDL:
            def __init__(self, opts):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *args):
                pass

            @staticmethod
            def extract_info(url, download=False):
                return {"title": "P", "entries": sample_generator()}

        monkeypatch.setattr(pl_mod, "YoutubeDL", MockYDL)
        res = get_playlist_info("https://youtube.com/playlist?list=test")
        assert res["success"] is True
        assert [e["is_available"] for e in res["entries"]] == [
            True,
            False,
            False,
            False,
            False,
        ]
        # Only available indices feed the download selector.
        from grablytic_engine.playlist import build_playlist_items

        avail = [e["index"] for e in res["entries"] if e["is_available"]]
        assert build_playlist_items(avail) == "1"
