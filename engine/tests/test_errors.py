from grablytic_engine.errors import GrablyticError, classify_error


class TestGrablyticError:
    @staticmethod
    def test_holds_fields():
        err = GrablyticError("ERROR_TEST", "something went wrong", recoverable=True)
        assert err.error_type == "ERROR_TEST"
        assert err.message == "something went wrong"
        assert err.recoverable is True

    @staticmethod
    def test_to_dict():
        err = GrablyticError("ERROR_TEST", "msg", True)
        d = err.to_dict()
        assert d == {
            "error_type": "ERROR_TEST",
            "error_message": "msg",
            "recoverable": True,
            "suggests_vpn": False,
        }

    @staticmethod
    def test_suggests_vpn():
        err = GrablyticError("ERROR_GEO_BLOCKED", "msg", True)
        assert err.suggests_vpn is True
        assert err.to_dict()["suggests_vpn"] is True


class TestClassifyError:
    @staticmethod
    def test_geo_blocked():
        exc = Exception("This video is not available in your country")
        err = classify_error(exc)
        assert err.error_type == "ERROR_GEO_BLOCKED"
        assert err.recoverable is True

    @staticmethod
    def test_age_restricted():
        exc = Exception("Sign in to confirm your age")
        err = classify_error(exc)
        assert err.error_type == "ERROR_AGE_RESTRICTED"
        assert err.recoverable is True

    @staticmethod
    def test_bot_check_maps_to_forbidden_for_cookie_guidance():
        exc = Exception(
            "ERROR: [youtube] RhxEmvngWBY: Sign in to confirm you're not "
            "a bot. Use --cookies-from-browser or --cookies"
        )
        err = classify_error(exc)
        assert err.error_type == "ERROR_FORBIDDEN"
        assert err.recoverable is True

    @staticmethod
    def test_private_video():
        exc = Exception("this video is private")
        err = classify_error(exc)
        assert err.error_type == "ERROR_PRIVATE"
        assert err.recoverable is True

    @staticmethod
    def test_video_unavailable():
        exc = Exception("Video unavailable")
        err = classify_error(exc)
        assert err.error_type == "ERROR_UNAVAILABLE"
        assert err.recoverable is False

    @staticmethod
    def test_rate_limited():
        exc = Exception("HTTP Error 429")
        err = classify_error(exc)
        assert err.error_type == "ERROR_RATE_LIMITED"
        assert err.recoverable is True

    @staticmethod
    def test_forbidden():
        exc = Exception("HTTP Error 403")
        err = classify_error(exc)
        assert err.error_type == "ERROR_FORBIDDEN"
        assert err.recoverable is True

    @staticmethod
    def test_no_formats():
        exc = Exception("no video formats found")
        err = classify_error(exc)
        assert err.error_type == "ERROR_FORMAT_UNAVAILABLE"
        assert err.recoverable is True

    @staticmethod
    def test_drm():
        exc = Exception("DRM")
        err = classify_error(exc)
        assert err.error_type == "ERROR_DRM"
        assert err.recoverable is False

    @staticmethod
    def test_unknown_error():
        exc = Exception("some random error")
        err = classify_error(exc)
        assert err.error_type == "ERROR_UNKNOWN"
        assert err.recoverable is True

    @staticmethod
    def test_honors_stderr():
        exc = Exception("transient glitch")
        err = classify_error(exc, stderr="quota exceeded")
        assert err.error_type == "ERROR_QUOTA_EXCEEDED"
        assert err.recoverable is False

    @staticmethod
    def test_case_insensitive_matching():
        exc = Exception("HTTP ERROR 429")
        err = classify_error(exc)
        assert err.error_type == "ERROR_RATE_LIMITED"

    @staticmethod
    def test_file_sharing_violation():
        exc = Exception("file sharing violation")
        err = classify_error(exc)
        assert err.error_type == "ERROR_FILE_LOCKED"


class TestClassifyPrecision:
    """engine half: precise classification (no substring false
    positives, no congestion→VPN misdirection) + sanitized messages."""

    @staticmethod
    def test_drm_filename_not_drm():
        err = classify_error(Exception("ERROR: file 'mydrmvideo.mkv' not found"))
        assert err.error_type != "ERROR_DRM"

    @staticmethod
    def test_drm_word_still_detected():
        err = classify_error(Exception("This video is DRM protected"))
        assert err.error_type == "ERROR_DRM"
        assert err.recoverable is False

    @staticmethod
    def test_timeout_is_network_not_ssl():
        err = classify_error(Exception("Connection timed out after 30 seconds"))
        assert err.error_type == "ERROR_NETWORK"
        assert err.suggests_vpn is False

    @staticmethod
    def test_dns_is_network_not_ssl():
        err = classify_error(Exception("Name or service not known"))
        assert err.error_type == "ERROR_NETWORK"
        assert err.suggests_vpn is False

    @staticmethod
    def test_genuine_ssl_stays_ssl():
        err = classify_error(Exception("certificate verify failed: self signed"))
        assert err.error_type == "ERROR_SSL_BLOCKED"
        assert err.suggests_vpn is True

    @staticmethod
    def test_proxy_creds_scrubbed_from_message():
        err = classify_error(Exception("Failed: http://user:s3cret@proxy:8080/"))
        assert "s3cret" not in err.message
        assert err.message

    @staticmethod
    def test_giant_message_capped():
        err = classify_error(Exception("x" * 5000))
        assert len(err.message) <= 520
