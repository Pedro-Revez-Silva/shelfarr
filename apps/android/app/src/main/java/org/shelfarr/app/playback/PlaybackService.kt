package org.shelfarr.app.playback

import android.app.PendingIntent
import android.app.SearchManager
import android.app.TaskStackBuilder
import android.content.Intent
import android.provider.MediaStore
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.DataSourceBitmapLoader
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.extractor.metadata.Chapter
import androidx.media3.session.CacheBitmapLoader
import androidx.media3.session.DefaultMediaNotificationProvider
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import org.shelfarr.app.R
import org.shelfarr.app.ShelfarrApplication
import org.shelfarr.app.core.AudioChapter
import org.shelfarr.app.reader.ReaderActivity
import org.shelfarr.app.ui.MainActivity

@OptIn(UnstableApi::class)
class PlaybackService : MediaSessionService() {
    private var session: MediaSession? = null
    private lateinit var open: PendingIntent
    private var openedBook: String? = null

    private fun openBook(publicationId: String): PendingIntent =
        TaskStackBuilder.create(this)
            .addNextIntent(Intent(this, MainActivity::class.java))
            .addNextIntent(ReaderActivity.intent(this, publicationId))
            .getPendingIntent(publicationId.hashCode(), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            ?: open

    override fun onCreate() {
        super.onCreate()
        val container = (application as ShelfarrApplication).container
        val network = OkHttpDataSource.Factory(container.httpClient)
        val dataSource = DefaultDataSource.Factory(this, network)

        val player = ExoPlayer.Builder(this)
            .setMediaSourceFactory(DefaultMediaSourceFactory(this).setDataSourceFactory(dataSource))
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setContentType(C.AUDIO_CONTENT_TYPE_SPEECH)
                    .setUsage(C.USAGE_MEDIA)
                    .build(),
                true,
            )
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_NETWORK)
            .setSeekBackIncrementMs(SEEK_BACK_MS)
            .setSeekForwardIncrementMs(SEEK_FORWARD_MS)
            .build()

        player.addListener(object : Player.Listener {
            override fun onTracksChanged(tracks: Tracks) {
                val assetId = player.currentMediaItem?.mediaId ?: return
                container.playback.onChaptersFound(assetId, chapters(tracks))
            }

            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                val book = mediaItem?.mediaMetadata?.extras?.getString(PlaybackController.EXTRA_READ_ALONG_PUBLICATION)
                if (book != openedBook) {
                    openedBook = book
                    session?.setSessionActivity(book?.let(::openBook) ?: open)
                }
            }
        })

        open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        session = MediaSession.Builder(this, player)
            .setSessionActivity(open)
            .setBitmapLoader(CacheBitmapLoader(DataSourceBitmapLoader.Builder(this).setDataSourceFactory(dataSource).build()))
            .setCallback(Callback)
            .build()

        setMediaNotificationProvider(
            DefaultMediaNotificationProvider.Builder(this).build().apply {
                setSmallIcon(R.drawable.ic_notification)
            },
        )
    }

    private fun chapters(tracks: Tracks): List<AudioChapter> {
        val found = LinkedHashMap<Long, AudioChapter>()
        for (group in tracks.groups) {
            for (index in 0 until group.length) {
                val metadata = group.getTrackFormat(index).metadata ?: continue
                for (entry in 0 until metadata.length()) {
                    val chapter = metadata.get(entry) as? Chapter ?: continue
                    found.getOrPut(chapter.startTimeMs) {
                        AudioChapter(
                            chapter.title?.value?.takeIf(String::isNotBlank),
                            chapter.startTimeMs,
                            chapter.endTimeMs.takeIf { it != C.TIME_UNSET && it > chapter.startTimeMs },
                        )
                    }
                }
            }
        }
        return found.values.sortedBy { it.startMs }
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = session

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val result = super.onStartCommand(intent, flags, startId)
        if (intent?.action != MediaStore.INTENT_ACTION_MEDIA_PLAY_FROM_SEARCH) return result

        val active = session
        val query = intent.getStringExtra(SearchManager.QUERY).orEmpty()
        if (active != null && matchesCurrentBook(active.player, query)) {
            addSession(active)
            Util.handlePlayButtonAction(active.player)
        } else if (sessions.isEmpty()) {
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        pauseAllPlayersAndStopSelf()
    }

    override fun onDestroy() {
        session?.run {
            player.release()
            release()
        }
        session = null
        super.onDestroy()
    }

    internal object Callback : MediaSession.Callback {
        override fun onConnectAsync(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
        ): ListenableFuture<MediaSession.ConnectionResult> {
            val result = MediaSession.ConnectionResult.AcceptedResultBuilder(session, controller)
            if (controller.uid != android.os.Process.myUid()) {
                val defaults = if (controller.isTrusted) {
                    MediaSession.ConnectionResult.DEFAULT_PLAYER_COMMANDS
                } else {
                    MediaSession.ConnectionResult.DEFAULT_UNTRUSTED_PLAYER_COMMANDS
                }
                result.setAvailablePlayerCommands(defaults.buildUpon().remove(Player.COMMAND_CHANGE_MEDIA_ITEMS).build())
            }
            return Futures.immediateFuture(result.build())
        }

        override fun onSetMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: MutableList<MediaItem>,
            startIndex: Int,
            startPositionMs: Long,
        ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> {
            val query = mediaItems.singleOrNull()?.requestMetadata?.searchQuery
                ?: if (controller.uid != android.os.Process.myUid()) {
                    return Futures.immediateFailedFuture(SecurityException("External controllers cannot set media items"))
                } else {
                    return super.onSetMediaItems(mediaSession, controller, mediaItems, startIndex, startPositionMs)
                }
            val player = mediaSession.player
            if (!matchesCurrentBook(player, query)) {
                return Futures.immediateFailedFuture(IllegalArgumentException("The requested book is not queued"))
            }
            val queue = List(player.mediaItemCount, player::getMediaItemAt)
            return Futures.immediateFuture(
                MediaSession.MediaItemsWithStartPosition(queue, player.currentMediaItemIndex, player.currentPosition),
            )
        }

        override fun onAddMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: MutableList<MediaItem>,
        ): ListenableFuture<MutableList<MediaItem>> {
            if (controller.uid != android.os.Process.myUid()) {
                return Futures.immediateFailedFuture(SecurityException("External controllers cannot add media items"))
            }
            val restored = mediaItems.mapTo(ArrayList()) { item ->
                item.buildUpon().setUri(item.requestMetadata.mediaUri).build()
            }
            return Futures.immediateFuture(restored)
        }
    }

    companion object {
        const val SEEK_BACK_MS = 15_000L
        const val SEEK_FORWARD_MS = 30_000L

        private fun matchesCurrentBook(player: Player, query: String): Boolean {
            val current = player.currentMediaItem ?: return false
            return query.isBlank() || current.mediaMetadata.title?.toString().equals(query.trim(), ignoreCase = true)
        }
    }
}
