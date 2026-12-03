package io.github.stupidgame.obs_flutter

import android.content.Context
import android.graphics.SurfaceTexture
import android.net.Uri
import android.view.Surface
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import com.pedro.encoder.input.sources.OrientationConfig
import com.pedro.encoder.input.sources.video.VideoSource

class UrlVideoSource(
    private val context: Context,
    private val url: Uri,
    private val onFailure: () -> Unit,
) : VideoSource() {
    private var player: ExoPlayer? = null
    private var target: Surface? = null

    override fun create(width: Int, height: Int, fps: Int, rotation: Int): Boolean =
        url.scheme in setOf("http", "https") && !url.host.isNullOrEmpty()

    override fun start(surfaceTexture: SurfaceTexture) {
        if (player != null) return
        this.surfaceTexture = surfaceTexture
        val surface = Surface(surfaceTexture)
        target = surface
        val playback = ExoPlayer.Builder(context).build()
        player = playback
        playback.trackSelectionParameters = playback.trackSelectionParameters.buildUpon()
            .setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, true)
            .build()
        playback.repeatMode = Player.REPEAT_MODE_ONE
        playback.setVideoSurface(surface)
        playback.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                if (player === playback) onFailure()
            }
        })
        playback.setMediaItem(MediaItem.fromUri(url))
        playback.prepare()
        playback.play()
    }

    override fun stop() {
        val old = player
        player = null
        old?.release()
        target?.release()
        target = null
    }

    override fun release() = stop()

    override fun isRunning(): Boolean = player != null

    override fun getOrientationConfig() = OrientationConfig(
        cameraOrientation = 0,
        isPortrait = rotation == 90 || rotation == 270,
    )
}
