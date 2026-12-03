package io.github.stupidgame.obs_flutter

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Paint
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import android.provider.Settings
import android.view.Surface
import androidx.core.content.FileProvider
import com.pedro.common.ConnectChecker
import com.pedro.encoder.input.gl.render.filters.`object`.TextFilterRender
import com.pedro.encoder.input.sources.video.Camera2Source
import com.pedro.encoder.input.sources.video.ScreenSource
import com.pedro.encoder.input.sources.video.VideoSource
import com.pedro.encoder.input.sources.audio.MicrophoneSource
import com.pedro.library.base.recording.RecordController
import com.pedro.library.rtmp.RtmpStream
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

class MainActivity : FlutterActivity(), EventChannel.StreamHandler {
    private data class Capture(
        val source: String,
        val width: Int,
        val height: Int,
        val portrait: Boolean,
        val bitrate: Int,
        val overlay: String,
        val muted: Boolean,
        val gain: Float,
        val url: String?,
    )

    private val main = Handler(Looper.getMainLooper())
    private lateinit var renderer: TextureRegistry
    private var events: EventChannel.EventSink? = null
    private var pendingCapture: Pair<Capture, MethodChannel.Result>? = null
    private var pendingImport: MethodChannel.Result? = null
    private var pendingFloatingStudio: Pair<Map<*, *>, MethodChannel.Result>? = null
    private var floatingStudio: ScreenStudioOverlay? = null
    private var resumed = false
    private var texture: TextureRegistry.SurfaceTextureEntry? = null
    private var surface: Surface? = null
    private var stream: RtmpStream? = null
    private var projection: MediaProjection? = null
    private var capture: Capture? = null
    private var streamState = "idle"
    private var generation = 0
    private var connectionTimeout: Runnable? = null
    private var recording: File? = null
    private var recordingHasFrames = false
    private val recordings get() = File(filesDir, "recordings").apply { mkdirs() }
    private val projectionManager get() = getSystemService(MediaProjectionManager::class.java)

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        renderer = flutterEngine.renderer
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "obs_flutter/studio").setMethodCallHandler(::handle)
        EventChannel(messenger, "obs_flutter/events").setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        events = sink
    }

    override fun onCancel(arguments: Any?) {
        events = null
    }

    private fun emit(type: String, vararg fields: Pair<String, Any?>) {
        events?.success(mapOf("type" to type, *fields))
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "load" -> result.success(getPreferences(MODE_PRIVATE).getString("studio", null))
                "save" -> {
                    check(getPreferences(MODE_PRIVATE).edit().putString("studio", call.arguments as String).commit())
                    result.success(null)
                }
                "activate" -> activate(
                    Capture(
                        call.argument<String>("source")!!,
                        call.argument<Int>("width")!!,
                        call.argument<Int>("height")!!,
                        call.argument<Boolean>("portrait")!!,
                        call.argument<Int>("bitrate")!!,
                        call.argument<String>("overlay")!!,
                        call.argument<Boolean>("muted")!!,
                        call.argument<Double>("gain")?.toFloat() ?: 1f,
                        call.argument<String>("url"),
                    ),
                    result,
                )
                "deactivate" -> {
                    closeCapture()
                    result.success(null)
                }
                "scene" -> {
                    changeScene(call.argument<String>("source")!!, call.argument<String>("overlay")!!)
                    result.success(null)
                }
                "mute" -> {
                    val muted = call.arguments as Boolean
                    val microphone = stream?.audioSource as? MicrophoneSource
                    if (muted) microphone?.mute() else microphone?.unMute()
                    capture = capture?.copy(muted = muted)
                    result.success(null)
                }
                "gain" -> {
                    val gain = (call.arguments as Double).toFloat().coerceIn(0f, 1f)
                    (stream?.audioSource as? MicrophoneSource)?.microphoneVolume = gain
                    capture = capture?.copy(gain = gain)
                    result.success(null)
                }
                "startStream" -> {
                    startStream(call.argument<String>("server")!!, call.argument<String>("key")!!)
                    result.success(null)
                }
                "stopStream" -> {
                    stopStream()
                    result.success(null)
                }
                "startRecord" -> {
                    startRecord()
                    result.success(null)
                }
                "stopRecord" -> {
                    stopRecord()
                    result.success(null)
                }
                "showFloatingStudio" -> requestFloatingStudio(call.arguments as Map<*, *>, result)
                "updateFloatingStudio" -> {
                    floatingStudio?.update(call.arguments as Map<*, *>)
                    result.success(null)
                }
                "hideFloatingStudio" -> {
                    hideFloatingStudio()
                    result.success(null)
                }
                "recordings" -> result.success(
                    recordings.listFiles().orEmpty()
                        .filter { it.extension == "mp4" && it.isFile }
                        .sortedByDescending { it.lastModified() }
                        .map { mapOf("name" to it.name, "bytes" to it.length()) },
                )
                "share" -> {
                    share(call.arguments as String)
                    result.success(null)
                }
                "pickPlugin" -> pickPlugin(result)
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            result.error("studio", "操作に失敗しました。権限、ストレージ、映像設定を確認してください。", null)
        }
    }

    private fun activate(config: Capture, result: MethodChannel.Result) {
        check(stream == null && pendingCapture == null)
        val permissions = buildList {
            add(Manifest.permission.RECORD_AUDIO)
            if (config.source == "back" || config.source == "front") add(Manifest.permission.CAMERA)
        }.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        pendingCapture = config to result
        try {
            if (permissions.isEmpty()) continueActivation()
            else requestPermissions(permissions.toTypedArray(), PERMISSIONS)
        } catch (_: Exception) {
            failCapture("キャプチャの権限を要求できませんでした。")
        }
    }

    private fun continueActivation() {
        if (pendingCapture?.first?.source == "screen") {
            startActivityForResult(projectionManager.createScreenCaptureIntent(), SCREEN_REQUEST)
        } else {
            finishActivation(null)
        }
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<String>, grants: IntArray) {
        super.onRequestPermissionsResult(code, permissions, grants)
        if (code != PERMISSIONS || pendingCapture == null) return
        try {
            if (grants.isNotEmpty() && grants.all { it == PackageManager.PERMISSION_GRANTED }) {
                continueActivation()
            } else {
                failCapture("設定でカメラ・マイクの権限を許可してください。")
            }
        } catch (_: Exception) {
            failCapture("キャプチャの権限を要求できませんでした。")
        }
    }

    override fun onActivityResult(code: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(code, resultCode, data)
        if (code == FLOATING_STUDIO_REQUEST) {
            val (state, result) = pendingFloatingStudio ?: return
            pendingFloatingStudio = null
            try {
                result.success(showFloatingStudio(state))
            } catch (_: Exception) {
                result.error("overlay", "フローティングスタジオを表示できませんでした。", null)
            }
            return
        }
        if (code == PLUGIN_REQUEST) {
            val result = pendingImport ?: return
            pendingImport = null
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                result.success(null)
                return
            }
            val uri = data.data!!
            Thread {
                try {
                    val bytes = requireNotNull(contentResolver.openInputStream(uri)).use { input ->
                        val buffer = ByteArray(MAX_PACK_BYTES + 1)
                        var offset = 0
                        while (offset < buffer.size) {
                            val count = input.read(buffer, offset, buffer.size - offset)
                            if (count < 0) break
                            offset += count
                        }
                        require(offset <= MAX_PACK_BYTES)
                        buffer.copyOf(offset)
                    }
                    main.post { result.success(bytes) }
                } catch (_: Exception) {
                    main.post {
                        result.error("plugin", "プラグインファイルを読み込めません（最大64 KB）。", null)
                    }
                }
            }.start()
            return
        }
        if (code != SCREEN_REQUEST || pendingCapture == null) return
        if (resultCode != Activity.RESULT_OK || data == null) {
            failCapture("画面共有の許可が取り消されました。")
            return
        }
        val ready = object : ResultReceiver(main) {
            override fun onReceiveResult(serviceCode: Int, resultData: Bundle?) {
                if (pendingCapture == null) return
                if (serviceCode != Activity.RESULT_OK) {
                    failCapture("画面共有サービスを開始できませんでした。")
                    return
                }
                try {
                    finishActivation(requireNotNull(projectionManager.getMediaProjection(resultCode, data)))
                } catch (_: Exception) {
                    failCapture("画面共有を開始できませんでした。")
                }
            }
        }
        try {
            startForegroundService(
                Intent(this, ScreenCaptureService::class.java).putExtra("ready", ready),
            )
        } catch (_: Exception) {
            failCapture("画面共有サービスを開始できませんでした。")
        }
    }

    private fun finishActivation(mediaProjection: MediaProjection?) {
        val (config, result) = pendingCapture ?: return
        projection = mediaProjection
        try {
            val video: VideoSource = if (mediaProjection != null) {
                ScreenSource(this, mediaProjection, object : MediaProjection.Callback() {
                    override fun onStop() {
                        main.post {
                            if (projection === mediaProjection) closeCapture("画面共有が終了しました。")
                        }
                    }
                })
            } else if (config.source == "media") {
                UrlVideoSource(applicationContext, Uri.parse(requireNotNull(config.url))) {
                    main.post {
                        if (capture?.source == "media" && capture?.url == config.url) {
                            closeCapture("動画 URL の映像を再生できませんでした。")
                        }
                    }
                }
            } else {
                camera(config)
            }
            val microphone = MicrophoneSource()
            microphone.microphoneVolume = config.gain
            if (config.muted) microphone.mute()
            val engine = RtmpStream(applicationContext, checker(++generation), video, microphone)
            stream = engine
            capture = config
            check(engine.prepareVideo(
                config.width,
                config.height,
                config.bitrate,
                rotation = if (config.portrait) 90 else 0,
            ))
            check(engine.prepareAudio(48_000, false, 128_000))
            if (mediaProjection != null) engine.getGlInterface().setForceRender(true, 30)

            // Keep the virtual display attached across recording/publishing starts and stops.
            val entry = renderer.createSurfaceTexture()
            texture = entry
            val width = if (config.portrait) config.height else config.width
            val height = if (config.portrait) config.width else config.height
            val previewWidth = if (mediaProjection == null) width else 2
            val previewHeight = if (mediaProjection == null) height else 2
            entry.surfaceTexture().setDefaultBufferSize(previewWidth, previewHeight)
            val output = Surface(entry.surfaceTexture())
            surface = output
            engine.startPreview(output, previewWidth, previewHeight)
            applyOverlay(engine, config.overlay)
            pendingCapture = null
            result.success(entry.id())
        } catch (_: Exception) {
            failCapture("キャプチャを開始できませんでした。端末の権限と解像度を確認してください。")
        }
    }

    private fun camera(config: Capture): Camera2Source = Camera2Source(applicationContext).apply {
        if (config.source == "front") switchCamera()
    }

    private fun changeScene(source: String, overlay: String) {
        val previous = requireNotNull(capture)
        val engine = requireNotNull(stream)
        val next = previous.copy(source = source, overlay = overlay)
        if (source != previous.source) {
            check(source != "screen" && previous.source != "screen")
            engine.changeVideoSource(camera(next))
        }
        if (overlay != previous.overlay) applyOverlay(engine, overlay)
        capture = next
    }

    private fun applyOverlay(engine: RtmpStream, overlay: String) {
        val gl = engine.getGlInterface()
        gl.clearFilters()
        if (overlay.isBlank()) return
        val filter = TextFilterRender()
        val config = requireNotNull(capture)
        val width = if (config.portrait) config.height else config.width
        val height = if (config.portrait) config.width else config.height
        val fontSize = height * 0.037f
        val textWidth = Paint().apply { textSize = fontSize }.measureText(overlay)
        filter.setText(overlay, fontSize, Color.WHITE, 0xCC101818.toInt())
        filter.setScale((textWidth / width * 100f).coerceIn(3f, 92f), 5f)
        filter.setPosition(4f, 87f)
        gl.addFilter(filter)
    }

    private fun failCapture(message: String) {
        val result = pendingCapture?.second
        pendingCapture = null
        closeCapture()
        result?.error("capture", message, null)
    }

    private fun closeCapture(message: String? = null) {
        hideFloatingStudio()
        val pendingOverlay = pendingFloatingStudio?.second
        pendingFloatingStudio = null
        pendingOverlay?.success(false)
        val engine = stream
        runCatching { stopRecord() }
        runCatching { stopStream() }
        generation++
        stream = null
        streamState = "idle"
        capture = null
        runCatching { engine?.release() }
        surface?.release()
        surface = null
        texture?.release()
        texture = null
        val oldProjection = projection
        projection = null
        oldProjection?.stop()
        stopService(Intent(this, ScreenCaptureService::class.java))
        if (message != null) emit("captureStopped", "message" to message)
    }

    private fun startStream(server: String, key: String) {
        val engine = requireNotNull(stream)
        check(streamState == "idle")
        streamState = "connecting"
        try {
            engine.startStream(server.trimEnd('/') + "/" + key)
            val timeout = Runnable {
                if (streamState == "connecting") stopStream("配信サーバーへの接続がタイムアウトしました。")
            }
            connectionTimeout = timeout
            main.postDelayed(timeout, 20_000)
        } catch (error: Exception) {
            stopStream()
            throw error
        }
    }

    private fun stopStream(message: String? = null) {
        connectionTimeout?.let(main::removeCallbacks)
        connectionTimeout = null
        if (streamState == "idle" || streamState == "stopping") return
        val engine = stream
        if (engine?.isStreaming != true) {
            streamState = "idle"
            emit("stream", "state" to "idle", "message" to message)
            return
        }
        streamState = "stopping"
        emit("stream", "state" to "stopping", "message" to message)
        engine.stopStream()
    }

    private fun checker(token: Int): ConnectChecker = object : ConnectChecker {
        override fun onConnectionStarted(url: String) = Unit
        override fun onConnectionSuccess() {
            if (generation != token || streamState != "connecting") return
            connectionTimeout?.let(main::removeCallbacks)
            connectionTimeout = null
            streamState = "live"
            emit("stream", "state" to "live")
        }
        override fun onConnectionFailed(reason: String) {
            if (generation == token) stopStream("配信サーバーとの接続に失敗しました。接続先とキーを確認してください。")
        }
        override fun onDisconnect() {
            if (generation != token) return
            if (streamState == "stopping") {
                streamState = "idle"
                emit("stream", "state" to "idle")
            } else if (streamState == "live") {
                stopStream("配信サーバーとの接続が終了しました。")
            }
        }
        override fun onAuthError() {
            if (generation == token) stopStream("配信サーバーが認証を拒否しました。")
        }
        override fun onAuthSuccess() = Unit
        override fun onNewBitrate(bitrate: Long) {
            main.post { if (generation == token && streamState == "live") emit("bitrate", "value" to bitrate) }
        }
    }

    private fun startRecord() {
        val engine = requireNotNull(stream)
        check(recording == null)
        val time = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date())
        val file = File(recordings, "OBS-$time-${UUID.randomUUID().toString().take(8)}.partial")
        recording = file
        recordingHasFrames = false
        try {
            engine.startRecord(file.absolutePath, listener = object : RecordController.Listener {
                override fun onStatusChange(status: RecordController.Status) {
                    if (status == RecordController.Status.RECORDING) {
                        main.post { if (recording == file) recordingHasFrames = true }
                    }
                }

                override fun onError(e: Exception?) {
                    main.post {
                        if (recording != file) return@post
                        recordingHasFrames = false
                        stopRecord("録画ファイルへの書き込みに失敗しました。")
                    }
                }
            })
            emit("recording", "active" to true)
        } catch (error: Exception) {
            recording = null
            runCatching { if (engine.isRecording) engine.stopRecord() }
            file.delete()
            throw error
        }
    }

    private fun stopRecord(error: String? = null) {
        val file = recording ?: return
        val hasFrames = recordingHasFrames
        recording = null
        recordingHasFrames = false
        val saved = runCatching {
            stream?.stopRecord()
            hasFrames && file.length() > 0 &&
                file.renameTo(File(recordings, file.nameWithoutExtension + ".mp4"))
        }.getOrDefault(false)
        if (!saved) file.delete()
        emit(
            "recording",
            "active" to false,
            "message" to (error ?: if (saved) "録画を保存しました。" else "保存できる映像がありませんでした。"),
        )
    }

    private fun pickPlugin(result: MethodChannel.Result) {
        check(pendingImport == null)
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        pendingImport = result
        try {
            startActivityForResult(intent, PLUGIN_REQUEST)
        } catch (error: Exception) {
            pendingImport = null
            throw error
        }
    }

    private fun share(name: String) {
        val file = File(recordings, name)
        require(file.name == name && file.extension == "mp4" && file.isFile)
        val uri = FileProvider.getUriForFile(this, "$packageName.recordings", file)
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "video/mp4"
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(Intent.createChooser(intent, null))
    }

    private fun requestFloatingStudio(state: Map<*, *>, result: MethodChannel.Result) {
        check(capture?.source == "screen" && projection != null && pendingFloatingStudio == null)
        if (Settings.canDrawOverlays(this)) {
            result.success(showFloatingStudio(state))
            return
        }
        pendingFloatingStudio = state to result
        try {
            startActivityForResult(
                Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")),
                FLOATING_STUDIO_REQUEST,
            )
        } catch (_: Exception) {
            pendingFloatingStudio = null
            result.error("overlay", "設定で「他のアプリの上に表示」を許可してください。", null)
        }
    }

    private fun showFloatingStudio(state: Map<*, *>): Boolean {
        if (capture?.source != "screen" || projection == null || !Settings.canDrawOverlays(this)) {
            return false
        }
        val panel = floatingStudio ?: ScreenStudioOverlay(this) { action ->
            when (action) {
                "close" -> hideFloatingStudio()
                "open" -> startActivity(Intent(this, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                })
                else -> emit("floatingStudioAction", "action" to action)
            }
        }
        panel.update(state)
        panel.show(visible = !resumed)
        floatingStudio = panel
        return true
    }

    private fun hideFloatingStudio() {
        val panel = floatingStudio ?: return
        floatingStudio = null
        panel.close()
        emit("floatingStudioClosed")
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        if (Settings.canDrawOverlays(this)) floatingStudio?.setVisible(false)
        else hideFloatingStudio()
    }

    override fun onPause() {
        resumed = false
        if (Settings.canDrawOverlays(this)) floatingStudio?.setVisible(true)
        else hideFloatingStudio()
        super.onPause()
    }

    override fun onStop() {
        super.onStop()
        if (capture?.source?.let { it != "screen" } == true) {
            closeCapture("アプリを離れたためカメラを停止しました。")
        }
    }

    override fun onDestroy() {
        closeCapture()
        super.onDestroy()
    }

    private companion object {
        const val PERMISSIONS = 5101
        const val SCREEN_REQUEST = 5102
        const val PLUGIN_REQUEST = 5103
        const val FLOATING_STUDIO_REQUEST = 5104
        const val MAX_PACK_BYTES = 64 * 1024
    }
}
