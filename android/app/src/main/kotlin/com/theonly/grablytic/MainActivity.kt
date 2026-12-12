package com.theonly.grablytic

import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import com.chaquo.python.PyObject
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import java.io.File

// --- Shared string constants -------------------------------------------
// One literal, one place: these keys and messages are used by more than
// one branch, and a literal repeated across the file is both a typo risk
// and a maintenance risk.
private const val KEY_SUCCESS = "success"
private const val KEY_ERROR = "error"
private const val KEY_GRANTED = "granted"
private const val KEY_EVENT = "event"
private const val KEY_SYSTEM = "system"
private const val KEY_SUPPORTED = "supported"
private const val KEY_TYPE = "type"
private const val KEY_VARIANT = "variant"
private const val KEY_FINISHED = "finished"
private const val DOWNLOAD_COMPLETE_CHANNEL = "download_complete"
private const val BIN_NODE = "node"
private const val BIN_DENO = "deno"
private const val BIN_FFMPEG = "ffmpeg"
private const val EMPTY_JSON = "{}"
private const val ENGINE_LOG_TAG = "GrablyticEngine"
private const val KEY_CACHE_DIR = "cache_dir"
private const val KEY_CONFIG = "config"
private const val KEY_URL = "url"
private const val ENGINE_MODULE = "grablytic_engine"
private const val KEY_ERROR_MESSAGE = "error_message"
private const val KEY_DOWNLOAD_ID = "download_id"
private const val KEY_PAUSED = "paused"
private const val KEY_CANCELLED = "cancelled"
private const val METHOD_DOWNLOAD_CANCEL = "download/cancel"
private const val METHOD_DOWNLOAD_PAUSE = "download/pause"
private const val ERR_ENGINE_UNAVAILABLE = "ERROR_ENGINE_UNAVAILABLE"
private const val MSG_ENGINE_NOT_READY = "Engine is not ready"
private const val MSG_PERMISSION_DENIED = "permission denied"
private const val LOG_SUFFIX = ".log"
private const val ACTIVITY_LEGACY = "com.theonly.grablytic.MainActivity_Legacy"
private const val ACTIVITY_DARK = "com.theonly.grablytic.MainActivity_Dark"
private const val ACTIVITY_LIGHT = "com.theonly.grablytic.MainActivity_Light"
private const val ACTIVITY_MAIN = "com.theonly.grablytic.MainActivity"
private const val KEY_LEGACY = "legacy"
private const val KEY_DARK = "dark"
private const val KEY_LIGHT = "light"
private const val KEY_INTERVAL_MINUTES = "interval_minutes"
private const val KEY_ENABLED = "enabled"
private const val ERR_RESUME_FAILED = "ERROR_RESUME_FAILED"
private const val PACKAGE_LOG_TAG = "BinaryPackages"
private const val KEY_PATH = "path"
private const val ERR_OPEN_FAILED = "open failed"
private const val ERR_NO_HANDLER = "no handler"
private const val NOTIFICATION_LOG_TAG = "GrablyticNotif"
private const val DOWNLOAD_COMPLETE_TITLE = "Download complete"
private const val KEY_TITLE = "title"
private const val MIME_ANY = "*/*"
private const val MIME_TEXT = "text/plain"
private const val MIME_MP4 = "video/mp4"
private const val MIME_3GPP = "video/3gpp"
private const val MIME_AUDIO_MP4 = "audio/mp4"
private const val MIME_OGG = "audio/ogg"
private const val MIME_JPEG = "image/jpeg"

/**
 * Hard cap on [MainActivity.activeCallbacks].
 *
 * Entries are removed on a terminal event, but a download whose terminal
 * never arrives (the engine process killed by the LMK, a Chaquopy crash,
 * a dropped event) used to keep its listener — and the Python callback it
 * holds — for the rest of the session. `ownedCallbackIds` only tracks what
 * THIS activity registered, so it cannot bound a process-wide map.
 */
private const val MAX_ACTIVE_CALLBACKS = 64

/** Insertion order of [MainActivity.activeCallbacks], oldest first. */
private val callbackOrder = java.util.concurrent.ConcurrentLinkedQueue<String>()

private val callbackLock = Any()

/**
 * Chaquopy callback contract for engine → Kotlin event delivery.
 * A public interface (not an anonymous `object : Any()`) so R8/ProGuard
 * cannot obfuscate or strip `onEvent` in release builds (re-audit #2).
 * Belt and braces: @Keep annotations (release builds run R8 full mode,
 * which has silently eaten proxied callbacks before).
 */
@androidx.annotation.Keep
interface EngineEventListener {
    @androidx.annotation.Keep
    fun onEvent(eventJson: String)
}

open class MainActivity : FlutterActivity() {
    private val ENGINE_CHANNEL = "com.theonly.grablytic/engine"
    private val PROGRESS_CHANNEL = "com.theonly.grablytic/progress"

    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())

    /**
     * Answers a MethodChannel result on the main thread, even when the
     * calling coroutine has been cancelled.
     *
     * The old code used `withContext(Dispatchers.Main) { result.success(..) }`.
     * Inside a cancelled coroutine `withContext` throws before the body
     * runs, so a reply that was due when the activity was destroyed (or
     * the scope cancelled) never reached the Dart side: the future hung
     * for ever and the UI showed a spinner that could not end.
     *
     * `NonCancellable` makes the delivery attempt independent of the
     * caller's cancellation. The `try/catch` covers the case where the
     * engine is already gone and the channel throws.
     */
    private suspend fun replySuccess(result: MethodChannel.Result, payload: Any?) {
        withContext(NonCancellable + Dispatchers.Main) {
            try {
                result.success(payload)
            } catch (_: Exception) {
            }
        }
    }

    /** Error counterpart of [replySuccess]. */
    private suspend fun replyError(
        result: MethodChannel.Result,
        code: String,
        message: String?,
        details: Any? = null,
    ) {
        withContext(NonCancellable + Dispatchers.Main) {
            try {
                result.error(code, message, details)
            } catch (_: Exception) {
            }
        }
    }

    /**
     * True when the engine's JSON answer carries a success flag set to true.
     *
     * The old code decided this with
     * `jsonStr.contains("\"success\": true")` — a substring test over
     * the WHOLE payload. A download title containing the literal text
     * A literal success flag flipped the verdict, and a different JSON
     * spacing (success:true without the space) slipped past the first test. The
     * payload is parsed instead.
     */
    private fun jsonReportsSuccess(jsonStr: String): Boolean {
        return try {
            val obj = org.json.JSONObject(jsonStr)
            obj.optBoolean(KEY_SUCCESS, false)
        } catch (_: Exception) {
            false
        }
    }

    private var methodChannel: MethodChannel? = null

    // FIFO of share URLs (was a single nullable var — two rapid
    // shares overwrote, the second silently lost). Bounded: overflow evicts
    // the oldest. Thread-safe for onNewIntent vs method-channel threads.
    private val sharedUrls = java.util.concurrent.ConcurrentLinkedQueue<String>()
    private var py: Python? = null

    /** Latched after a failed `Python.start`: Chaquopy forbids a retry. */
    @Volatile
    private var pyStartFailed = false

    private var dataDir: String? = null
    private var outputDir: String? = null
    private var ffmpegPath: String? = null
    private var aria2cPath: String? = null
    private var pendingNotifResult: MethodChannel.Result? = null
    private var notifPromptShown = false

    /** This activity's own progress sink (see the listener registry). */
    private var myEventSink: EventChannel.EventSink? = null

    /**
     * Download ids whose event listener THIS activity registered.
     *
     * `activeCallbacks` is process-wide, so a destroyed activity left its
     * entries behind for entries whose download never reached a terminal
     * event.
     */
    private val ownedCallbackIds = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    companion object {
        private const val REQ_POST_NOTIFICATIONS = 4101

        // Backlog bound for rapid shares (mirrors Dart _maxPendingShares).
        private const val MAX_QUEUED_SHARES = 50

        // Terminals missed per detach gap (mirrors the engine queue vocabulary).
        private const val MAX_UNDELIVERED_TERMINALS = 50
        private val TERMINAL_EVENTS = setOf(KEY_FINISHED, KEY_ERROR, KEY_CANCELLED, KEY_PAUSED)

        val activeCallbacks = java.util.concurrent.ConcurrentHashMap<String, Any>()

        // Every registered listener, not a single shared sink.
        //
        // MainActivity and ShareActivity each run their own Flutter engine
        // (and their own Dart isolate) and both listen on the same
        // EventChannel name. The old code kept ONE static sink, so the
        // second listener silently REPLACED the first: while the share
        // overlay was open, the main activity's download cards stopped
        // receiving progress events, and the share overlay received the
        // main activity's events.
        private val eventSinks = java.util.concurrent.CopyOnWriteArrayList<EventChannel.EventSink>()

        /** Sinks that are currently attached, for a broadcast dispatch. */
        fun currentEventSinks(): List<EventChannel.EventSink> = eventSinks.toList()

        fun registerEventSink(sink: EventChannel.EventSink) {
            if (!eventSinks.contains(sink)) eventSinks.add(sink)
        }

        /**
         * Detaches ONE listener.
         *
         * A null sink means "this activity never had a listener". It must
         * NOT clear the registry: the other activity's listener would
         * lose its sink and stop receiving events — exactly the
         * cross-activity theft the registry exists to prevent.
         */
        fun unregisterEventSink(sink: EventChannel.EventSink) {
            eventSinks.remove(sink)
        }
        private val terminalLock = Any()
        private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

        // Process-wide missed-terminal buffer (see instance comment above).
        // Insertion-ordered eviction: the queue mirrors map keys oldest
        // first, so overflow evicts the OLDEST id — never a random one
        // (the old ConcurrentHashMap.keys.firstOrNull() was unordered).
        private val undeliveredTerminals =
            java.util.concurrent.ConcurrentHashMap<String, String>()
        private val undeliveredOrder =
            java.util.concurrent.ConcurrentLinkedQueue<String>()

        // Stash one terminal for the next onListen. Same-id re-arrival
        // refreshes recency instead of duplicating. Never throws.
        private fun bufferTerminal(id: String, eventJson: String) {
            synchronized(terminalLock) {
                try {
                    if (undeliveredTerminals.containsKey(id)) {
                        undeliveredOrder.remove(id)
                    } else {
                        while (undeliveredTerminals.size >= MAX_UNDELIVERED_TERMINALS) {
                            val oldest = undeliveredOrder.poll() ?: break
                            undeliveredTerminals.remove(oldest)
                        }
                    }
                    undeliveredTerminals[id] = eventJson
                    undeliveredOrder.offer(id)
                } catch (_: Exception) {
                }
            }
        }

        // Flush oldest-first to a live sink. Each entry is removed only
        // after a successful success() call, so a mid-flush failure keeps
        // the unsent tail buffered instead of dropping it (the old code
        // cleared before the loop and broke on first throw).
        private fun flushTerminals(events: EventChannel.EventSink) {
            synchronized(terminalLock) {
                while (true) {
                    val id = undeliveredOrder.peek() ?: return
                    val json = undeliveredTerminals[id] ?: run {
                        undeliveredOrder.remove(id)
                        continue
                    }
                    try {
                        events.success(json)
                    } catch (_: Exception) {
                        return
                    }
                    undeliveredOrder.remove(id)
                    undeliveredTerminals.remove(id)
                }
            }
        }

        fun reportTerminalTimeout(id: String) {
            val eventJson = org.json.JSONObject().apply {
                put(KEY_TYPE, KEY_EVENT)
                put(KEY_DOWNLOAD_ID, id)
                put(KEY_EVENT, KEY_ERROR)
                put("error_type", "ERROR_TIMEOUT")
                put(KEY_ERROR_MESSAGE, "Download paused: background execution limit reached. Re-open app to resume.")
                put("suggests_vpn", false)
            }.toString()

            bufferTerminal(id, eventJson)
            mainHandler.post {
                currentEventSinks().forEach { flushTerminals(it) }
            }
        }

        // Media-store visibility scan (companion-static with explicit
        // context/dir: progress listeners outlive activity recreations and
        // must not capture the Activity). Files land via raw rename
        // (yt-dlp MoveFiles), which never notifies MediaStore — without
        // this scan they exist on disk but stay invisible in every media
        // browser. scanFileExact hits the finished path from the engine
        // event (never thumbnail sidecars); the recursive walk is the
        // self-healing fallback (real files land in Video/<name> and
        // Audio/<name> subfolders). Never throws.
        private fun scanRecentMedia(ctx: android.content.Context, outDir: String?) {
            try {
                val root = outDir?.let(::File)?.takeIf { it.isDirectory } ?: return
                val cutoff = System.currentTimeMillis() - 2 * 60 * 60 * 1000
                val files = ArrayList<File>()
                collectRecentMedia(root, cutoff, files)
                files.forEach { f ->
                    try {
                        android.media.MediaScannerConnection.scanFile(
                            ctx,
                            arrayOf(f.absolutePath),
                            null,
                            null,
                        )
                    } catch (_: Exception) {
                    }
                }
            } catch (_: Exception) {
            }
        }

        private fun collectRecentMedia(dir: File, cutoff: Long, out: ArrayList<File>) {
            val kids = try {
                dir.listFiles()
            } catch (_: Exception) {
                null
            } ?: return
            for (f in kids) {
                try {
                    if (f.isDirectory) {
                        // Skip hidden/cache dirs ( temp segments, .tmp work files).
                        if (!f.name.startsWith(".")) collectRecentMedia(f, cutoff, out)
                    } else if (f.isFile && f.lastModified() >= cutoff &&
                        f.extension.lowercase() in MEDIA_EXTS &&
                        !isThumbnailSidecar(f)
                    ) {
                        out.add(f)
                    }
                } catch (_: Exception) {
                }
            }
        }

        private fun scanFileExact(ctx: android.content.Context, path: String?) {
            try {
                if (path.isNullOrEmpty()) return
                val f = File(path)
                if (!f.isFile) return
                if (f.extension.lowercase() !in MEDIA_EXTS) return
                android.media.MediaScannerConnection.scanFile(
                    ctx,
                    arrayOf(f.absolutePath),
                    null,
                    null,
                )
            } catch (_: Exception) {
            }
        }

        private fun isThumbnailSidecar(f: File): Boolean {
            // writethumbnail sidecars share the media basename (<name>.jpg next
            // to <name>.mp4). A same-basename media file means "thumbnail".
            if (f.extension.lowercase() !in THUMB_EXTS) return false
            val base = f.nameWithoutExtension
            val parent = try { f.parentFile } catch (_: Exception) { null } ?: return false
            return MEDIA_EXTS.any { ext ->
                try {
                    File(parent, "$base.$ext").isFile
                } catch (_: Exception) {
                    false
                }
            }
        }

        private val MEDIA_MIME_TYPES = mapOf(
            "mp4" to MIME_MP4,
            "m4v" to MIME_MP4,
            "mov" to MIME_MP4,
            "mkv" to "video/x-matroska",
            "webm" to "video/webm",
            "avi" to "video/x-msvideo",
            "3gp" to MIME_3GPP,
            "3g2" to MIME_3GPP,
            "mp3" to "audio/mpeg",
            "m4a" to MIME_AUDIO_MP4,
            "m4b" to MIME_AUDIO_MP4,
            "opus" to MIME_OGG,
            "ogg" to MIME_OGG,
            "oga" to MIME_OGG,
            "weba" to "audio/webm",
            "wav" to "audio/wav",
            "flac" to "audio/flac",
            "aac" to "audio/aac",
        )
        private val THUMB_MIME_TYPES = mapOf(
            "jpg" to MIME_JPEG,
            "jpeg" to MIME_JPEG,
            "png" to "image/png",
            "webp" to "image/webp",
        )
        private val MEDIA_EXTS = MEDIA_MIME_TYPES.keys + setOf("ts", "mts", "mpg", "mpeg", "aiff", "aif")
        private val THUMB_EXTS = THUMB_MIME_TYPES.keys
    }

    private fun appPackageUri(): android.net.Uri =
        android.net.Uri.fromParts("package", packageName, null)

    private fun handleSendText(intent: Intent?) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_SEND -> {
                if (intent.type == MIME_TEXT) {
                    val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT) ?: return
                    // SEC-03: cap inbound share text — a multi-MB EXTRA_TEXT from a
                    // malicious app would otherwise ride into regex + UI state.
                    // 8 KB still fits any real URL several times over.
                    if (sharedText.length > 8192) return
                    val urlRegex = "(https?://[\\w\\d:#@%/;$~()'*&+-=\\?\\.\\!\\[\\]]+)".toRegex()
                    val match = urlRegex.find(sharedText)
                    if (match != null) {
                        enqueueSharedUrl(match.value)
                        // Consume-once (Seal/asilichenko pattern): without this,
                        // activity recreation re-runs configureFlutterEngine →
                        // handleSendText with the SAME intent and re-queues a
                        // duplicate. removeExtra keeps a second distinct share
                        // of the same URL working (new intent still has it).
                        try { intent.removeExtra(Intent.EXTRA_TEXT) } catch (_: Exception) {}
                    }
                }
            }
            Intent.ACTION_VIEW -> {
                // Deep link: https URL opened into the app (BROWSABLE
                // intent-filter). Queue it like a share so Dart's drain loop
                // picks it up. Capped — a malicious link cannot flood memory.
                val data = intent.dataString ?: return
                if (data.length > 8192) return
                if (data.startsWith("http://") || data.startsWith("https://")) {
                    enqueueSharedUrl(data)
                    // Consume-once for VIEW (same recreation hazard as SEND):
                    // clear data so a re-run with the same intent is a no-op,
                    // while a fresh VIEW intent with the same URL still queues.
                    try { intent.data = null } catch (_: Exception) {}
                }
            }
        }
    }

    private fun enqueueSharedUrl(url: String) {
        while (sharedUrls.size >= MAX_QUEUED_SHARES) sharedUrls.poll()
        sharedUrls.offer(url)
        // The queue is the single source of truth (exactly-once via poll).
        // This push is a WAKE-UP HINT only: Dart ignores the payload and
        // drains via intent/get_shared, so one native enqueue yields exactly
        // one Dart handling (the old Dart code enqueued the push payload AND
        // drained the same URL → double "choose quality" sheet).
        scope.launch(Dispatchers.Main) {
            methodChannel?.invokeMethod("intent/shared_url", mapOf(KEY_URL to url))
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleSendText(intent)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            try {
                pendingNotifResult?.success(mapOf(KEY_SUCCESS to true, KEY_GRANTED to granted))
            } catch (_: Exception) {
            }
            pendingNotifResult = null
        }
    }

    private fun notificationsGranted(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return androidx.core.content.ContextCompat.checkSelfPermission(
            this, android.Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun batteryExempt(): Boolean {
        return try {
            val pm = getSystemService(POWER_SERVICE) as PowerManager
            pm.isIgnoringBatteryOptimizations(packageName)
        } catch (_: Exception) {
            false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Python.start() is deliberately NOT called here any more.
        //
        // It ran on the platform thread during engine configuration, so
        // every launch paid for the interpreter before the first frame —
        // and the first engine call after it (`paths/set`) imports
        // `grablytic_engine`, which pulls in yt-dlp: measured 40.5 MiB
        // RSS and ~480 modules for a launch that may only show
        // onboarding. The VM now starts on the first native engine call
        // (see ensurePython), which is the first moment anything
        // actually needs it.
        setupChannels(flutterEngine)
        handleSendText(intent)
    }

    /**
     * Starts the Chaquopy VM on demand and returns the handle.
     *
     * Every handler that needs Python runs inside
     * `scope.launch(Dispatchers.IO)`, so this is where the cost belongs;
     * none of them can be reached without a Dart caller asking for
     * engine work. `Python.start` is itself synchronized, and every
     * other entry point (the poll worker, DownloadService) guards on
     * `Python.isStarted()`, so concurrent first calls are safe.
     *
     * Returns null only if the interpreter could not be started at all —
     * the caller answers with ERR_ENGINE_UNAVAILABLE, which is the same
     * contract the old `py ?:` checks had.
     */
    @Synchronized
    private fun ensurePython(): Python? {
        // Chaquopy does not allow retrying a failed start ("startNative
        // will cause a native crash if called more than once"), so the
        // failure is latched: every later call answers unavailable
        // instead of re-attempting a start that cannot succeed.
        if (pyStartFailed) return null
        return try {
            if (!Python.isStarted()) {
                Python.start(AndroidPlatform(applicationContext))
            }
            Python.getInstance().also { py = it }
        } catch (e: Exception) {
            pyStartFailed = true
            android.util.Log.e(ENGINE_LOG_TAG, "Python.start failed: ${e.message}")
            null
        }
    }

    private fun pyJson(obj: PyObject): String {
        val python = py ?: return EMPTY_JSON
        return try {
            val jsonMod = python.getModule("json")
            jsonMod.callAttr("dumps", obj).toString()
        } catch (_: Exception) {
            EMPTY_JSON
        }
    }

    /**
     * Serializes a config Map to a JSON string for Python. Chaquopy delivers
     * Kotlin/Java Maps as live java.util.HashMap proxies — NOT real Python
     * mappings — so `{**config}` in Python dies with
     * "TypeError: 'HashMap' object is not a mapping". JSON crosses cleanly
     * (recursive, null-safe) and Python coerces it back via coerce_config().
     */
    private fun configJson(config: Map<String, Any>?): String {
        if (config == null) return EMPTY_JSON
        return try {
            org.json.JSONObject(config as Map<*, *>).toString()
        } catch (_: Exception) {
            EMPTY_JSON
        }
    }

    @androidx.annotation.Keep
    private class ProcessEngineEventListener(
        private val appContext: android.content.Context,
        private val outDir: String?,
    ) : EngineEventListener {
        private var noSinkWarned = false

        private fun updateTerminalNotification(id: String, event: org.json.JSONObject) {
            when (event.optString(KEY_EVENT)) {
                KEY_FINISHED -> {
                    DownloadService.finished(appContext, id)
                    scanFileExact(appContext, event.optString("file_path", null))
                    scanRecentMedia(appContext, outDir)
                }
                KEY_ERROR -> DownloadService.failed(
                    appContext,
                    id,
                    event.optString(KEY_ERROR_MESSAGE, null).takeIf { it.isNotEmpty() },
                )
                KEY_PAUSED -> DownloadService.done(appContext, id)
                KEY_CANCELLED -> DownloadService.done(appContext, id, true)
            }
        }

        private fun parseDownloadEvent(eventJson: String): org.json.JSONObject? =
            try {
                org.json.JSONObject(eventJson).takeIf {
                    it.optString(KEY_TYPE) == KEY_EVENT && it.optString(KEY_DOWNLOAD_ID).isNotEmpty()
                }
            } catch (_: Exception) {
                null
            }

        private fun updateDownloadNotification(id: String, event: org.json.JSONObject) {
            try {
                when (event.optString(KEY_EVENT)) {
                    "downloading" -> {
                        val downloaded = event.optLong("downloaded_bytes", 0)
                        val total = event.optLong("total_bytes", 0)
                        val speed = event.optLong("speed", 0)
                        val percent = if (total > 0) ((downloaded * 100) / total).toInt().coerceIn(0, 99) else -1
                        DownloadService.update(
                            appContext,
                            id,
                            percent,
                            speedBps = speed,
                            downloadedBytes = downloaded,
                            totalBytes = total,
                        )
                    }
                    "postprocessing" -> {
                        DownloadService.updateStage(appContext, id, event.optString("stage_label", "Processing..."))
                    }
                    in TERMINAL_EVENTS -> {
                        activeCallbacks.remove(id)
                        updateTerminalNotification(id, event)
                    }
                }
            } catch (_: Exception) {}
        }

        private fun deliverLiveEvent(eventJson: String) {
            if (currentEventSinks().isNotEmpty()) {
                mainHandler.post {
                    for (sink in currentEventSinks()) {
                        try { sink.success(eventJson) } catch (_: Exception) {}
                    }
                }
            } else if (!noSinkWarned) {
                noSinkWarned = true
                android.util.Log.w(ENGINE_LOG_TAG, "EventChannel sink null — Flutter is not listening")
            }
        }

        override fun onEvent(eventJson: String) {
            val event = parseDownloadEvent(eventJson)
            if (event == null) {
                deliverLiveEvent(eventJson)
                return
            }

            val id = event.optString(KEY_DOWNLOAD_ID)
            updateDownloadNotification(id, event)
            if (event.optString(KEY_EVENT) in TERMINAL_EVENTS) {
                // Buffer before posting so terminal events survive Activity detach.
                bufferTerminal(id, eventJson)
                mainHandler.post {
                    currentEventSinks().forEach { flushTerminals(it) }
                }
            } else {
                deliverLiveEvent(eventJson)
            }
        }
    }

    /**
     * Register Flutter method handlers and the engine event stream.
     * Engine calls run on IO coroutines; download/start retains a bounded
     * callback reference for delivery. Stream listeners receive buffered
     * terminal events when attached.
     */
    // skipcq: KT-R1006
    private fun setupChannels(flutterEngine: FlutterEngine) {
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, ENGINE_CHANNEL)
        methodChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "activity/finish" -> {
                    finish()
                    result.success(mapOf(KEY_SUCCESS to true))
                }
                "notification/show_error" -> {
                    val downloadId = call.argument<String>(KEY_DOWNLOAD_ID) ?: "err_${System.currentTimeMillis()}"
                    val title = call.argument<String>(KEY_TITLE) ?: "Download failed"
                    val error = call.argument<String>(KEY_ERROR) ?: "Extraction or download failed"
                    DownloadService.failed(applicationContext, downloadId, "$title: $error")
                    result.success(mapOf(KEY_SUCCESS to true))
                }
                "notification/show_success" -> {
                    val downloadId = call.argument<String>(KEY_DOWNLOAD_ID) ?: "ok_${System.currentTimeMillis()}"
                    val title = call.argument<String>(KEY_TITLE) ?: DOWNLOAD_COMPLETE_TITLE
                    val message = call.argument<String>("message") ?: title
                    // Gate on runtime permission (Android 13+) — matches NotificationManagerCompat.areNotificationsEnabled
                    // contract. Prevents SecurityException and silent drop (caught below as fallback).
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !notificationsGranted()) {
                        result.success(mapOf(KEY_SUCCESS to false, KEY_GRANTED to false, KEY_ERROR to MSG_PERMISSION_DENIED)) // skipcq: KT-W1042
                        return@setMethodCallHandler
                    }
                    try {
                        val mgr = applicationContext.getSystemService(android.app.NotificationManager::class.java)
                        if (mgr != null) {
                            // Ensure channel exists (mirrors DownloadService.ensureChannel)
                            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
                                if (mgr.getNotificationChannel(DOWNLOAD_COMPLETE_CHANNEL) == null) {
                                    mgr.createNotificationChannel(
                                        android.app.NotificationChannel(
                                            DOWNLOAD_COMPLETE_CHANNEL,
                                            DOWNLOAD_COMPLETE_TITLE,
                                            android.app.NotificationManager.IMPORTANCE_HIGH,
                                        ).apply { description = "Alerts when a download finishes" },
                                    )
                                }
                            }
                            val openApp = try {
                                val launch = packageManager.getLaunchIntentForPackage(packageName)
                                val target = launch ?: android.content.Intent(this, MainActivity::class.java)
                                android.app.PendingIntent.getActivity(
                                    this,
                                    0,
                                    target,
                                    android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_IMMUTABLE,
                                )
                            } catch (_: Exception) { null }
                            val notif = androidx.core.app.NotificationCompat.Builder(applicationContext, DOWNLOAD_COMPLETE_CHANNEL)
                                .setContentTitle(title)
                                .setContentText(message)
                                .setStyle(androidx.core.app.NotificationCompat.BigTextStyle().bigText(message))
                                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                                .setContentIntent(openApp)
                                .setAutoCancel(true)
                                .setCategory(androidx.core.app.NotificationCompat.CATEGORY_STATUS)
                                .setPriority(androidx.core.app.NotificationCompat.PRIORITY_HIGH)
                                .build()
                            try {
                                mgr.notify(downloadId.hashCode(), notif)
                            } catch (e: SecurityException) {
                                android.util.Log.w(NOTIFICATION_LOG_TAG, "POST_NOTIFICATIONS denied for success: ${e.message}")
                                result.success(mapOf(KEY_SUCCESS to false, KEY_GRANTED to false, KEY_ERROR to (e.message ?: MSG_PERMISSION_DENIED))) // skipcq: KT-W1042
                                return@setMethodCallHandler
                            }
                        }
                    } catch (e: SecurityException) {
                        android.util.Log.w(NOTIFICATION_LOG_TAG, "POST_NOTIFICATIONS denied: ${e.message}")
                        result.success(mapOf(KEY_SUCCESS to false, KEY_GRANTED to false, KEY_ERROR to (e.message ?: MSG_PERMISSION_DENIED))) // skipcq: KT-W1042
                        return@setMethodCallHandler
                    }
                    result.success(mapOf(KEY_SUCCESS to true, KEY_GRANTED to true))
                }
                "intent/get_shared" -> {
                    // Pops one URL per call (null when empty) so the Dart
                    // drain loop collects every queued share, in order.
                    result.success(mapOf(KEY_URL to sharedUrls.poll()))
                }
                // Open a URL with the system resolver (ACTION_VIEW): if an
                // app registered for the host (e.g. the GitHub app for
                // github.com links) Android offers it, otherwise the browser.
                // http(s) + mailto only, fail-closed. No extra dependency.
                // Package-visibility note (API 30+): resolveActivity returns
                // null for undeclared intents, so never gate on it — just
                // startActivity and catch ActivityNotFoundException.
                "intent/open_url" -> {
                    val url = call.argument<String>(KEY_URL)
                    try {
                        val uri = android.net.Uri.parse(url)
                        val scheme = uri?.scheme?.lowercase()
                        if (uri == null || (scheme != "http" && scheme != "https" && scheme != "mailto")) {
                            result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to "only http(s)/mailto URLs"))
                        } else {
                            val view = Intent(Intent.ACTION_VIEW, uri).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            try {
                                startActivity(view)
                                result.success(mapOf(KEY_SUCCESS to true))
                            } catch (e: android.content.ActivityNotFoundException) {
                                result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to ERR_NO_HANDLER))
                            }
                        }
                    } catch (e: Exception) {
                        result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to (e.message ?: ERR_OPEN_FAILED)))
                    }
                }
                // Open a downloaded media file in the system player via
                // FileProvider (file:// URIs are blocked on API 24+).
                "intent/open_file" -> {
                    val path = call.argument<String>(KEY_PATH)
                    try {
                        if (path.isNullOrEmpty()) {
                            result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to "missing path"))
                        } else {
                            val file = File(path)
                            // SEC-004: the provider is rooted at shared storage
                            // (the download folder is a user choice), so this is
                            // the gate that decides what may be shared. Contains
                            // the path in the configured download folder, after
                            // canonicalisation, before any URI is minted.
                            if (!DownloadPathGuard.isOpenable(file, outputDir)) {
                                result.success(
                                    mapOf(
                                        KEY_SUCCESS to false,
                                        KEY_ERROR to "path outside the download folder",
                                    ),
                                )
                            } else if (!file.isFile) {
                                result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to "file not found"))
                            } else {
                                val uri = androidx.core.content.FileProvider.getUriForFile(
                                    this@MainActivity,
                                    "$packageName.fileprovider",
                                    file,
                                )
                                val mime = mimeTypeForFile(file.name)
                                val view = Intent(Intent.ACTION_VIEW).apply {
                                    setDataAndType(uri, mime)
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                try {
                                    startActivity(view)
                                    result.success(mapOf(KEY_SUCCESS to true))
                                } catch (e: android.content.ActivityNotFoundException) {
                                    result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to ERR_NO_HANDLER))
                                }
                            }
                        }
                    } catch (e: Exception) {
                        result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to (e.message ?: ERR_OPEN_FAILED)))
                    }
                }
                "paths/set" -> {
                    this.dataDir = call.argument<String>("data_dir")
                    val outputDir = call.argument<String>("output_dir")
                    this.outputDir = outputDir
                    val dartFfmpegPath = call.argument<String>("ffmpeg_path")
                    val cacheDir = call.argument<String>(KEY_CACHE_DIR)
                    val cookiesPath = call.argument<String>("cookies_path")
                    this.aria2cPath = call.argument<String>("aria2c_path")
                    val dartDenoPath = call.argument<String>("deno_path")
                    val poToken = call.argument<String>("po_token")
                    // "Detailed engine logging" from Settings. The engine
                    // applies it here because this is the one call every
                    // platform makes before any work starts (#100).
                    val logLevel = call.argument<String>("log_level")

                    // Bundled jniLibs binaries win: only APK-origin files are
                    // executable on targetSdk > 28. Dart-sent bin/ paths are
                    // kept as fallback (desktop flows, -PskipNativePackages).
                    // Resolution runs on Dispatchers.IO below (file I/O +
                    // --version probes must stay off the main thread).
                    scope.launch(Dispatchers.IO) {
                        val bins = try {
                            BinaryPackageManager.init(applicationContext)
                        } catch (_: Exception) {
                            emptyMap()
                        }
                        val allLdDirs = listOfNotNull(
                            bins[BIN_FFMPEG]?.ldLibDir,
                            bins[BIN_DENO]?.ldLibDir,
                            bins[BIN_NODE]?.ldLibDir,
                            applicationContext.applicationInfo.nativeLibraryDir,
                        ).distinct()
                        val binStatuses = BinaryPackageManager.status(bins, allLdDirs).associateBy { it.name }
                        for (s in binStatuses.values) {
                            android.util.Log.i(
                                PACKAGE_LOG_TAG,
                                "${s.name}: ok=${s.ok} version=${s.version} ${s.detail}",
                            )
                        }
                        val ffmpegBin = bins[BIN_FFMPEG]?.takeIf { binStatuses[BIN_FFMPEG]?.ok == true }
                        val denoBin = bins[BIN_DENO]?.takeIf { binStatuses[BIN_DENO]?.ok == true }
                        val nodeBin = bins[BIN_NODE]?.takeIf { binStatuses[BIN_NODE]?.ok == true }
                        ffmpegPath = ffmpegBin?.executable ?: dartFfmpegPath
                        val ffmpegLdPath = allLdDirs.joinToString(":").takeIf { it.isNotEmpty() }
                        val resolvedNodePath = nodeBin?.executable
                        val resolvedDenoPath = denoBin?.executable ?: dartDenoPath
                        if (denoBin == null && nodeBin == null) {
                            // No working JS runtime (e.g. armeabi-v7a ships
                            // no deno and node probe failed): the Dart-sent
                            // bin/ fallback above is NOT executable on
                            // targetSdk > 28, so YouTube extraction will
                            // fail at download time. Say so now in logcat
                            // instead of surfacing minutes later as a
                            // generic engine exec failure.
                            android.util.Log.w(
                                PACKAGE_LOG_TAG,
                                "no working JS runtime (deno/node absent or probe-failed); " +
                                    "YouTube EJS challenges cannot run on this device",
                            )
                        }
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            // The engine FAILS CLOSED on a non-absolute
                            // root (it is the trust anchor for every
                            // derived path). The old code threw that
                            // verdict away and answered
                            // a success answer unconditionally, so the
                            // app believed it was configured while the
                            // engine had rejected the paths.
                            val setPathsResult = engine.callAttr("set_paths", dataDir, outputDir, ffmpegPath, cacheDir, cookiesPath, aria2cPath, resolvedDenoPath, poToken, ffmpegLdPath, resolvedNodePath, logLevel)
                            replySuccess(result, pyJson(setPathsResult))
                        } catch (e: Exception) {
                            replyError(result, "ERROR_INVALID_PATH", e.message, null)
                        }
                    }
                }
                "engine/bootstrap" -> {
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val bootstrapResult = engine.callAttr("bootstrap")

                            // Force executable flag on freshly downloaded binaries
                            ffmpegPath?.let { path ->
                                val file = File(path)
                                if (file.exists()) file.setExecutable(true, false)
                            }
                            aria2cPath?.let { path ->
                                val file = File(path)
                                if (file.exists()) file.setExecutable(true, false)
                            }
                            dataDir?.let { dir ->
                                val ffmpegFile = File(dir, "bin/ffmpeg")
                                if (ffmpegFile.exists()) ffmpegFile.setExecutable(true, false)
                                val aria2cFile = File(dir, "bin/aria2c")
                                if (aria2cFile.exists()) aria2cFile.setExecutable(true, false)
                            }

                            val jsonStr = pyJson(bootstrapResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_BOOTSTRAP_FAILED", e.message, null)
                        }
                    }
                }
                "download/start" -> {
                    val url = call.argument<String>(KEY_URL)
                    val downloadId = call.argument<String>(KEY_DOWNLOAD_ID)
                    val config = call.argument<Map<String, Any>>(KEY_CONFIG)
                    val networkType = call.argument<String>("network_type")

                    val showAlert = try {
                        @Suppress("UNCHECKED_CAST")
                        (config as? Map<*, *>)?.get("completion_alerts") as? Boolean
                    } catch (_: Exception) {
                        null
                    } ?: true
                    val title = try {
                        android.net.Uri.parse(url).host ?: url
                    } catch (_: Exception) {
                        downloadId
                    }

                    // Start the foreground service on the main thread during the
                    // user gesture.
                    try {
                        DownloadService.start(
                            this@MainActivity,
                            downloadId ?: "unknown",
                            title ?: "Download",
                            showAlert,
                        )
                    } catch (e: Exception) {
                        android.util.Log.w(ENGINE_LOG_TAG, "DownloadService.start failed: ${e.message}")
                    }

                    // Keep-alive: check POST_NOTIFICATIONS on Main thread while foreground
                    if (!notifPromptShown && !notificationsGranted() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        notifPromptShown = true
                        try {
                            androidx.core.app.ActivityCompat.requestPermissions(
                                this@MainActivity,
                                arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),
                                REQ_POST_NOTIFICATIONS,
                            )
                        } catch (_: Exception) {
                        }
                    }

                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)

                            val eventCallback = ProcessEngineEventListener(applicationContext, outputDir)
                            val ownedId = downloadId
                            if (ownedId != null) {
                                registerActiveCallback(ownedId, eventCallback)
                            }

                            val startResult = engine.callAttr("start_download", url, downloadId, configJson(config), networkType, eventCallback)
                            val jsonStr = pyJson(startResult)
                            if (downloadId != null && !jsonReportsSuccess(jsonStr)) {
                                activeCallbacks.remove(downloadId)
                            }
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            if (downloadId != null) {
                                activeCallbacks.remove(downloadId)
                            }
                            replyError(result, "ERROR_START_FAILED", e.message, null)
                        }
                    }
                }
                "download/clear_archive" -> {
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val cleared = engine.callAttr("clear_download_archive")
                            val jsonStr = pyJson(cleared)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_ARCHIVE_FAILED", e.message, null)
                        }
                    }
                }
                "download/queue_status" -> {
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val status = engine.callAttr("get_queue_status")
                            val jsonStr = pyJson(status)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_QUEUE_FAILED", e.message, null)
                        }
                    }
                }
                "download/set_concurrency" -> {
                    val maxConcurrent = call.argument<Int>("max_concurrent") ?: 2
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val updated = engine.callAttr("set_max_concurrent", maxConcurrent)
                            val jsonStr = pyJson(updated)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_CONCURRENCY_FAILED", e.message, null)
                        }
                    }
                }
                METHOD_DOWNLOAD_PAUSE, METHOD_DOWNLOAD_CANCEL -> {
                    val pause = call.method == METHOD_DOWNLOAD_PAUSE
                    val downloadId = call.argument<String>(KEY_DOWNLOAD_ID)
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val function = if (pause) "pause_download" else "cancel_download"
                            val cancelResult = engine.callAttr(function, downloadId)
                            val jsonStr = pyJson(cancelResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, if (pause) "ERROR_PAUSE_FAILED" else "ERROR_CANCEL_FAILED", e.message, null)
                        }
                    }
                }
                "formats/get" -> {
                    val url = call.argument<String>(KEY_URL)
                    val config = call.argument<Map<String, Any>>(KEY_CONFIG)
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val formatsResult = engine.callAttr("get_formats", url, configJson(config))
                            val jsonStr = pyJson(formatsResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_FORMATS_FAILED", e.message, null)
                        }
                    }
                }
                "playlist/info" -> {
                    val url = call.argument<String>(KEY_URL)
                    val config = call.argument<Map<String, Any>>(KEY_CONFIG)
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val playlistResult = engine.callAttr("get_playlist_info", url, configJson(config))
                            val jsonStr = pyJson(playlistResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_PLAYLIST_FAILED", e.message, null)
                        }
                    }
                }
                "search/query" -> {
                    val query = call.argument<String>("query") ?: ""
                    val site = call.argument<String>("site") ?: "youtube"
                    val limit = call.argument<Int>("limit") ?: 20
                    val config = call.argument<Map<String, Any>>(KEY_CONFIG)
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val searchResult = engine.callAttr("search_query", query, site, limit, configJson(config))
                            val jsonStr = pyJson(searchResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_SEARCH_FAILED", e.message, null)
                        }
                    }
                }
                "resume/scan" -> {
                    val cacheDir = call.argument<String>(KEY_CACHE_DIR)
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val resumeResult = engine.callAttr("scan_resume_candidates", cacheDir)
                            val jsonStr = pyJson(resumeResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, ERR_RESUME_FAILED, e.message, null)
                        }
                    }
                }
                "resume/report" -> {
                    val cacheDir = call.argument<String>(KEY_CACHE_DIR)
                    val filepath = call.argument<String>("filepath")
                    val success = call.argument<Boolean>(KEY_SUCCESS) ?: false
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val reportResult = engine.callAttr(
                                "report_resume_attempt",
                                cacheDir,
                                filepath,
                                success,
                            )
                            val jsonStr = pyJson(reportResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, ERR_RESUME_FAILED, e.message, null)
                        }
                    }
                }
                "system/battery_status" -> {
                    result.success(mapOf(KEY_SUCCESS to true, KEY_SUPPORTED to true, "exempt" to batteryExempt()))
                }
                "system/network_metered" -> {
                    // Seal parity (PreferenceUtil.isNetworkAvailableForDownload):
                    // the platform meteredness verdict, not a transport guess —
                    // catches metered Wi-Fi hotspots that a wifi-vs-cell check
                    // would wrongly allow. No permission required for this call.
                    // Fail closed (metered=true): Dart prompts instead of
                    // silently spending data.
                    val metered = try {
                        val cm = getSystemService(android.content.Context.CONNECTIVITY_SERVICE)
                            as? android.net.ConnectivityManager
                        cm?.isActiveNetworkMetered == true
                    } catch (_: Exception) {
                        true
                    }
                    result.success(mapOf(KEY_SUCCESS to true, KEY_SUPPORTED to true, "metered" to metered))
                }
                "system/battery_request" -> {
                    // Play policy: exemption prompts must be user-initiated
                    // with rationale — this handler only runs from the
                    // Settings toggle. Direct request first, system screen
                    // fallback (e.g. permission missing on some ROMs).
                    var launched = false
                    try {
                        val intent = Intent(
                            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                            appPackageUri(),
                        )
                        startActivity(intent)
                        launched = true
                    } catch (_: Exception) {
                        try {
                            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            launched = true
                        } catch (_: Exception) {
                        }
                    }
                    result.success(mapOf(KEY_SUCCESS to launched))
                }
                "system/notification_status" -> {
                    val supported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                    result.success(mapOf(KEY_SUCCESS to true, KEY_SUPPORTED to supported, KEY_GRANTED to notificationsGranted()))
                }
                "system/notification_settings" -> {
                    // Denial recovery: deep-link to this app's notification
                    // settings (permanently-denied / "don't ask again" path).
                    var launched = false
                    try {
                        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                            }
                        } else {
                            Intent(
                                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                appPackageUri(),
                            )
                        }
                        startActivity(intent)
                        launched = true
                    } catch (_: Exception) {
                        try {
                            startActivity(
                                Intent(
                                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                    appPackageUri(),
                                ),
                            )
                            launched = true
                        } catch (_: Exception) {
                        }
                    }
                    result.success(mapOf(KEY_SUCCESS to launched))
                }
                "system/notification_request" -> {
                    if (notificationsGranted()) {
                        result.success(mapOf(KEY_SUCCESS to true, KEY_GRANTED to true))
                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        pendingNotifResult?.let {
                            try { it.success(mapOf(KEY_SUCCESS to false)) } catch (_: Exception) {}
                        }
                        pendingNotifResult = result
                        androidx.core.app.ActivityCompat.requestPermissions(
                            this,
                            arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),
                            REQ_POST_NOTIFICATIONS,
                        )
                    } else {
                        result.success(mapOf(KEY_SUCCESS to true, KEY_GRANTED to true))
                    }
                }
                "engine/update_check" -> {
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val updateResult = engine.callAttr("update_check")
                            val jsonStr = pyJson(updateResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_UPDATE_FAILED", e.message, null)
                        }
                    }
                }
                "engine/set_update_channel" -> {
                    val channel = call.argument<String>("channel")
                    scope.launch(Dispatchers.IO) {
                        try {
                            val python = ensurePython() ?: run {
                                // The engine is not up. The old code did
                                // `return@launch` here, which left the
                                // MethodChannel.Result unanswered: the Dart
                                // future never completed and the caller
                                // waited for ever.
                                replyError(result, ERR_ENGINE_UNAVAILABLE, MSG_ENGINE_NOT_READY)
                                return@launch
                            }
                            val engine = python.getModule(ENGINE_MODULE)
                            val channelResult = engine.callAttr("set_update_channel", channel)
                            val jsonStr = pyJson(channelResult)
                            replySuccess(result, jsonStr)
                        } catch (e: Exception) {
                            replyError(result, "ERROR_CHANNEL_FAILED", e.message, null)
                        }
                    }
                }
                "log/export_to_downloads" -> {
                    val sourcePath = call.argument<String>("source_path")
                    val displayName = call.argument<String>("display_name")
                    scope.launch(Dispatchers.IO) {
                        try {
                            if (sourcePath.isNullOrEmpty() || displayName.isNullOrEmpty()) {
                                throw IllegalArgumentException("missing args")
                            }
                            // Best-effort engine flush so the export includes
                            // the crash line itself. persistent_flush covers
                            // server_logs.log (stdlib handler); flush_log_sinks
                            // covers engine_YYYY-MM-DD.txt (64 KiB / 5 s
                            // DEBUG batch in logger.py) — without both, the
                            // copy can miss the newest bytes.
                            try {
                                val engine = py?.getModule(ENGINE_MODULE)
                                engine?.callAttr("persistent_flush")
                                engine?.callAttr("flush_log_sinks")
                            } catch (_: Exception) {
                            }
                            val dest = exportFileToDownloads(File(sourcePath), displayName)
                            withContext(Dispatchers.Main) {
                                result.success(mapOf(KEY_SUCCESS to true, KEY_PATH to dest))
                            }
                        } catch (e: Exception) {
                            withContext(Dispatchers.Main) {
                                result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to (e.message ?: "export failed")))
                            }
                        }
                    }
                }
                "schedule/sync" -> {
                    val enabled = call.argument<Boolean>(KEY_ENABLED) ?: false
                    val intervalMinutes = (call.argument<Int>(KEY_INTERVAL_MINUTES) ?: 60).toLong().coerceAtLeast(15L)
                    val wifiOnly = call.argument<Boolean>("wifi_only") ?: true
                    val requiresCharging = call.argument<Boolean>("requires_charging") ?: false

                    ObservedSourcesPollWorker.schedule(
                        context = applicationContext,
                        enabled = enabled,
                        intervalMinutes = intervalMinutes,
                        wifiOnly = wifiOnly,
                        requiresCharging = requiresCharging,
                    )
                    result.success(mapOf(KEY_SUCCESS to true))
                }
                "queue_reminder/sync" -> {
                    val enabled = call.argument<Boolean>(KEY_ENABLED) ?: false
                    val intervalMinutes = (call.argument<Int>(KEY_INTERVAL_MINUTES) ?: 180).toLong().coerceAtLeast(15L)
                    QueueReminderWorker.schedule(
                        context = applicationContext,
                        enabled = enabled,
                        intervalMinutes = intervalMinutes,
                    )
                    result.success(mapOf(KEY_SUCCESS to true))
                }
                "launcher/set_icon" -> { // skipcq: KT-W1042
                    val variant = call.argument<String>(KEY_VARIANT) ?: KEY_SYSTEM // skipcq: KT-W1042
                    try {
                        val pm = packageManager
                        val pkg = packageName
                        val main = android.content.ComponentName(pkg, ACTIVITY_MAIN)
                        val light = android.content.ComponentName(pkg, ACTIVITY_LIGHT)
                        val dark = android.content.ComponentName(pkg, ACTIVITY_DARK)
                        val legacy = android.content.ComponentName(pkg, ACTIVITY_LEGACY)
                        val all = mapOf(
                            KEY_SYSTEM to main,
                            KEY_LIGHT to light,
                            KEY_DARK to dark,
                            KEY_LEGACY to legacy,
                        )
                        val target = all[variant] ?: main
                        // Enable target first, then disable others (DONT_KILL_APP to avoid process kill)
                        pm.setComponentEnabledSetting(target, PackageManager.COMPONENT_ENABLED_STATE_ENABLED, PackageManager.DONT_KILL_APP)
                        for ((k, comp) in all) {
                            if (comp != target) {
                                pm.setComponentEnabledSetting(comp, PackageManager.COMPONENT_ENABLED_STATE_DISABLED, PackageManager.DONT_KILL_APP)
                            }
                        }
                        result.success(mapOf(KEY_SUCCESS to true, KEY_VARIANT to variant))
                    } catch (e: Exception) { // skipcq: KT-W1009
                        result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to (e.message ?: "set_icon failed")))
                    }
                }
                "launcher/get_icon" -> {
                    try {
                        val pm = packageManager
                        val pkg = packageName
                        val states = mapOf(
                            KEY_SYSTEM to pm.getComponentEnabledSetting(android.content.ComponentName(pkg, ACTIVITY_MAIN)),
                            KEY_LIGHT to pm.getComponentEnabledSetting(android.content.ComponentName(pkg, ACTIVITY_LIGHT)),
                            KEY_DARK to pm.getComponentEnabledSetting(android.content.ComponentName(pkg, ACTIVITY_DARK)),
                            KEY_LEGACY to pm.getComponentEnabledSetting(android.content.ComponentName(pkg, ACTIVITY_LEGACY)),
                        )
                        val enabled = states.entries.firstOrNull { it.value == PackageManager.COMPONENT_ENABLED_STATE_ENABLED }?.key
                            ?: if (states[KEY_SYSTEM] != PackageManager.COMPONENT_ENABLED_STATE_DISABLED) KEY_SYSTEM else KEY_SYSTEM
                        result.success(mapOf(KEY_SUCCESS to true, KEY_VARIANT to enabled, "states" to states))
                    } catch (e: Exception) { // skipcq: KT-W1009
                        result.success(mapOf(KEY_SUCCESS to false, KEY_ERROR to (e.message ?: "get_icon failed")))
                    }
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, PROGRESS_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                // Per-listener sink. The registry keeps every attached
                // listener, so a second activity (the share overlay) no
                // longer steals the first one's sink.
                private var events: EventChannel.EventSink? = null

                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    this.events = events
                    myEventSink = events
                    events?.let {
                        registerEventSink(it)
                        flushTerminals(it)
                    }
                }

                override fun onCancel(arguments: Any?) {
                    events?.let { unregisterEventSink(it) }
                    this.events = null
                }
            },
        )
    }

    /**
     * Tracks this activity's engine callback for [id], evicting the oldest
     * entry when the process-wide map is full.
     *
     * Eviction also drops the id from [ownedCallbackIds]: the activity no
     * longer holds a callback for it, so `onDestroy` must not try to
     * remove it again on someone else's behalf.
     */
    private fun registerActiveCallback(id: String, callback: Any) {
        synchronized(callbackLock) {
            activeCallbacks[id] = callback
            ownedCallbackIds.add(id)
            // Re-registering an id must not leave a second queue entry
            // behind, or the first eviction would drop a live download.
            callbackOrder.remove(id)
            callbackOrder.add(id)
            while (activeCallbacks.size > MAX_ACTIVE_CALLBACKS) {
                val oldest = callbackOrder.poll() ?: break
                if (oldest == id) {
                    // Never evict the entry we are adding; it is the newest.
                    callbackOrder.add(oldest)
                    break
                }
                activeCallbacks.remove(oldest)
                ownedCallbackIds.remove(oldest)
            }
        }
    }

    override fun onDestroy() {
        scope.cancel()
        // The listener registry is process-wide; drop THIS activity's
        // sink so a destroyed activity does not keep receiving events
        // (and does not keep the Flutter engine alive through it).
        // A null sink (this activity never had a listener) detaches
        // nothing — the other activity's sink stays.
        myEventSink?.let { unregisterEventSink(it) }
        myEventSink = null
        // The callback map is process-wide too. Entries for downloads
        // that never reached a terminal event (the activity was
        // destroyed mid-download) used to stay for the whole session,
        // holding the listener — and its engine callback — alive.
        for (id in ownedCallbackIds) {
            activeCallbacks.remove(id)
        }
        ownedCallbackIds.clear()
        super.onDestroy()
    }

    /** Extension → MIME for ACTION_VIEW. Video/audio first (the app's
     * media), common containers covered explicitly; falls back to the
     * system MimeTypeMap, then a wildcard type so a chooser still appears
     * instead of failing closed. Never throws. */
    // skipcq: KT-R1006
    private fun mimeTypeForFile(name: String): String {
        val lower = name.lowercase()
        val ext = lower.substringAfterLast('.', "")
        val mapped = MEDIA_MIME_TYPES[ext] ?: THUMB_MIME_TYPES[ext]
        if (mapped != null) return mapped
        return try {
            android.webkit.MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(ext) ?: MIME_ANY
        } catch (_: Exception) {
            MIME_ANY
        }
    }

    /**
     * Copies an app-private file (log) to the public Download folder so the
     * user can reach it with any file manager — app-private dirs are not
     * browsable on Android 12+. API 29+: MediaStore (no permission needed
     * for our own entries). API 24-28: legacy public path (covered by the
     * manifest's maxSdkVersion-29 WRITE_EXTERNAL_STORAGE).
     *
     * ytdlnis parity notes: DISPLAY_NAME carries a timestamp prefix so
     * repeat exports of `server_logs.log` never collide; files over 5 MB
     * export as a tail (header + last 5 MB) instead of failing with
     * "log too large" — large engine logs are exactly the ones users need
     * to hand over for triage.
     */
    // skipcq: KT-R1006
    private fun exportFileToDownloads(src: File, displayName: String): String {
        require(src.isFile) { "log file missing" }
        // Dart passes `grablytic logs - YYYY-MM-DD HH-mm-ss.log` (no
        // colons). Preserve spaces/dots/dashes; strip path separators and
        // colons; ensure .log. Falls back to a spec-shaped name, never blank.
        var safeName = displayName.replace(Regex("[/\\\\:]"), "_").trim()
            .takeIf { it.isNotEmpty() } ?: "grablytic logs - export.log"
        if (!safeName.endsWith(LOG_SUFFIX, ignoreCase = true)) safeName += LOG_SUFFIX
        val maxBytes = 5 * 1024 * 1024L
        val srcLen = try { src.length() } catch (_: Exception) { 0L }

        // Tail-export large files (ytdlnis truncates match-filter noise for
        // the same reason: the newest bytes are the actionable ones).
        // Returns null when the whole file fits, else (header, offset).
        fun tailWindow(): Pair<String, Long>? {
            if (srcLen <= maxBytes) return null
            val header = "... [TRUNCATED — showing last 5 MB of ${srcLen / 1024} KB] ...\n"
            return header to (srcLen - maxBytes)
        }
        if (android.os.Build.VERSION.SDK_INT >= 29) {
            val values = android.content.ContentValues().apply {
                put(android.provider.MediaStore.MediaColumns.DISPLAY_NAME, safeName)
                put(android.provider.MediaStore.MediaColumns.MIME_TYPE, MIME_TEXT)
                put(
                    android.provider.MediaStore.MediaColumns.RELATIVE_PATH,
                    android.os.Environment.DIRECTORY_DOWNLOADS + "/Grablytic-logs",
                )
                put(android.provider.MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(
                android.provider.MediaStore.Downloads.EXTERNAL_CONTENT_URI, values,
            ) ?: throw java.io.IOException("MediaStore insert failed")
            try {
                contentResolver.openOutputStream(uri)?.use { out ->
                    val window = tailWindow()
                    if (window == null) {
                        src.inputStream().use { it.copyTo(out) }
                    } else {
                        out.write(window.first.toByteArray(Charsets.UTF_8))
                        java.io.RandomAccessFile(src, "r").use { raf ->
                            raf.seek(window.second)
                            val buf = ByteArray(64 * 1024)
                            while (true) {
                                val n = raf.read(buf)
                                if (n <= 0) break
                                out.write(buf, 0, n)
                            }
                        }
                        // Align to next newline is best-effort here (byte
                        // copy); the header already marks truncation.
                    }
                } ?: throw java.io.IOException("MediaStore open failed")
            } catch (e: Exception) { // skipcq: KT-W1009 KT-W1064
                try { contentResolver.delete(uri, null, null) } catch (_: Exception) {}
                throw e
            }
            val done = android.content.ContentValues().apply {
                put(android.provider.MediaStore.MediaColumns.IS_PENDING, 0)
            }
            contentResolver.update(uri, done, null, null)
            return "Download/Grablytic-logs/$safeName"
        } else {
            @Suppress("DEPRECATION")
            val dir = File(
                android.os.Environment.getExternalStoragePublicDirectory(
                    android.os.Environment.DIRECTORY_DOWNLOADS,
                ),
                "Grablytic-logs",
            )
            dir.mkdirs()
            val dest = File(dir, safeName)
            val window = tailWindow()
            if (window == null) {
                src.copyTo(dest, overwrite = true)
            } else {
                dest.outputStream().use { out ->
                    out.write(window.first.toByteArray(Charsets.UTF_8))
                    java.io.RandomAccessFile(src, "r").use { raf ->
                        raf.seek(window.second)
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = raf.read(buf)
                            if (n <= 0) break
                            out.write(buf, 0, n)
                        }
                    }
                }
            }
            return dest.absolutePath
        }
    }
}
