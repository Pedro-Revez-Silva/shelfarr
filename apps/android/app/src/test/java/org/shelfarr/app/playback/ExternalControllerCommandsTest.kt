package org.shelfarr.app.playback

import android.app.Application
import android.os.Bundle
import android.os.Process
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.session.MediaSession
import androidx.test.core.app.ApplicationProvider
import java.util.concurrent.ExecutionException
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(UnstableApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class ExternalControllerCommandsTest {
    private lateinit var player: ExoPlayer
    private lateinit var session: MediaSession

    @Before
    fun setUp() {
        val context = ApplicationProvider.getApplicationContext<Application>()
        player = ExoPlayer.Builder(context).build()
        player.setMediaItem(
            MediaItem.Builder()
                .setMediaId("asset-1")
                .setUri("https://example.org/a.mp3")
                .setMediaMetadata(MediaMetadata.Builder().setTitle("The Lighthouse Keeper").build())
                .build(),
        )
        session = MediaSession.Builder(context, player).setId("external-controller-test").build()
    }

    @After
    fun tearDown() {
        session.release()
        player.release()
    }

    private fun controller(uid: Int, trusted: Boolean = true) = MediaSession.ControllerInfo.createTestOnlyControllerInfo(
        "com.example.controller", 0, uid, 0, 0, trusted, Bundle.EMPTY, true,
    )

    private fun connect(uid: Int, trusted: Boolean = true) =
        PlaybackService.Callback.onConnectAsync(session, controller(uid, trusted)).get()

    private fun searchItem(query: String) = MediaItem.Builder()
        .setRequestMetadata(MediaItem.RequestMetadata.Builder().setSearchQuery(query).build())
        .build()

    private fun failureOf(items: List<MediaItem>, uid: Int): Throwable? = try {
        PlaybackService.Callback.onSetMediaItems(session, controller(uid), items.toMutableList(), 0, 0).get()
        null
    } catch (error: ExecutionException) {
        error.cause
    }

    @Test
    fun `external controllers keep set media item for voice search but cannot change the queue`() {
        val external = connect(Process.myUid() + 1)
        assertTrue(external.isAccepted)
        assertTrue(external.availablePlayerCommands.contains(Player.COMMAND_SET_MEDIA_ITEM))
        assertFalse(external.availablePlayerCommands.contains(Player.COMMAND_CHANGE_MEDIA_ITEMS))
        assertTrue(external.availablePlayerCommands.contains(Player.COMMAND_PLAY_PAUSE))
        assertTrue(external.availablePlayerCommands.contains(Player.COMMAND_PREPARE))
        assertTrue(external.availablePlayerCommands.contains(Player.COMMAND_SEEK_BACK))

        val untrusted = connect(Process.myUid() + 2, trusted = false)
        assertTrue(untrusted.isAccepted)
        assertFalse(untrusted.availablePlayerCommands.contains(Player.COMMAND_CHANGE_MEDIA_ITEMS))
        assertFalse(untrusted.availablePlayerCommands.contains(Player.COMMAND_SET_MEDIA_ITEM))

        val own = connect(Process.myUid())
        assertTrue(own.availablePlayerCommands.contains(Player.COMMAND_SET_MEDIA_ITEM))
        assertTrue(own.availablePlayerCommands.contains(Player.COMMAND_CHANGE_MEDIA_ITEMS))
        assertTrue(own.availablePlayerCommands.contains(Player.COMMAND_PLAY_PAUSE))
    }

    @Test
    fun `external search requests resolve to the queued book and other items are refused`() {
        val external = Process.myUid() + 1
        val resolved = PlaybackService.Callback
            .onSetMediaItems(session, controller(external), mutableListOf(searchItem("the lighthouse keeper ")), 0, 0)
            .get()
        assertEquals(listOf("asset-1"), resolved.mediaItems.map { it.mediaId })

        val blank = PlaybackService.Callback.onSetMediaItems(session, controller(external), mutableListOf(searchItem("")), 0, 0).get()
        assertEquals(listOf("asset-1"), blank.mediaItems.map { it.mediaId })

        assertTrue(failureOf(listOf(searchItem("Another Book")), external) is IllegalArgumentException)
        val plain = MediaItem.Builder().setMediaId("injected").setUri("https://attacker.example/x.mp3").build()
        assertTrue(failureOf(listOf(plain), external) is SecurityException)
        assertTrue(failureOf(listOf(plain, searchItem("The Lighthouse Keeper")), external) is SecurityException)
    }
}
