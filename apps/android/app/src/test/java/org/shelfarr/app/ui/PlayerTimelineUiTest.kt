package org.shelfarr.app.ui

import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.assertIsEnabled
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.shelfarr.app.core.ApiJson
import org.shelfarr.app.core.Asset
import org.shelfarr.app.core.AudioChapter
import org.shelfarr.app.core.BookType
import org.shelfarr.app.core.Publication
import org.shelfarr.app.playback.PlaybackSnapshot
import org.shelfarr.app.core.SyncStatus
import org.shelfarr.app.ui.player.PlayerContent
import org.shelfarr.app.ui.player.PlayerRoute
import org.shelfarr.app.ui.player.PlayerState
import org.shelfarr.app.ui.player.PlayerControls
import org.shelfarr.app.ui.theme.AppearanceMode
import org.shelfarr.app.ui.theme.ShelfarrTheme

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class PlayerTimelineUiTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private class RecordingControls : PlayerControls {
        val seeks = mutableListOf<Pair<Int, Long>>()
        val trackChanges = mutableListOf<Int>()
        override fun togglePlay() = Unit
        override fun seekTo(trackIndex: Int, positionMs: Long) {
            seeks += trackIndex to positionMs
        }
        override fun skipBack() = Unit
        override fun skipForward() = Unit
        override fun playTrack(index: Int) {
            trackChanges += index
        }
        override fun playChapter(chapter: AudioChapter) = Unit
        override fun setSpeed(speed: Float) = Unit
        override fun setSleepTimer(minutes: Int?) = Unit
    }

    private fun track(id: String, position: Int, timeline: String?): Asset {
        val field = timeline?.let { ""","audio_timeline":$it""" }.orEmpty()
        return ApiJson.decodeFromString(
            """{"id":"$id","filename":"$id.m4b","media_type":"audio/mp4","format":"m4b","content_url":"/c/$id","position":$position$field}""",
        )
    }

    private val chapters = """{"duration_seconds":600,"chapters":[
        {"title":"The Vestibule","start_seconds":0,"end_seconds":200},
        {"title":"The Drowned Halls","start_seconds":200,"end_seconds":600}]}"""
    private val tracks = listOf(track("a", 0, chapters), track("b", 1, """{"duration_seconds":1200,"chapters":[]}"""))
    private val book = Publication("p", "Piranesi", bookType = BookType.AUDIOBOOK, assets = tracks)
    private val inFirstChapter = PlaybackSnapshot(publication = book, tracks = tracks, positionMs = 150_000, durationMs = 600_000)

    private fun show(snapshot: PlaybackSnapshot, controls: PlayerControls) = mutableStateOf(snapshot).also { state ->
        compose.setContent {
            ShelfarrTheme(AppearanceMode.LIGHT) { PlayerContent(state.value, null, controls) }
        }
    }

    @Test
    fun `the scrubber and its times describe the current chapter and the whole book`() {
        show(inFirstChapter.copy(chapters = tracks[0].audioTimeline!!.chapters), RecordingControls())
        compose.onNodeWithText("The Vestibule").assertExists()
        compose.onNodeWithText("-0:50").assertExists()
        compose.onNodeWithText("Chapter length 3:20").assertExists()
        compose.onNodeWithContentDescription("Book position 2:30").assert(hasText("2:30"))
        compose.onNodeWithContentDescription("27:30 left in book").assert(hasText("-27:30"))
        compose.onNodeWithContentDescription("Position")
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "2:30 of 3:20 in The Vestibule"))
    }

    @Test
    fun `whole-book time left is hidden while a later track's length is unknown`() {
        val unknown = listOf(tracks[0], track("b", 1, null))
        show(inFirstChapter.copy(tracks = unknown, chapters = tracks[0].audioTimeline!!.chapters), RecordingControls())
        compose.onNodeWithText("-0:50").assertExists()
        compose.onNode(hasContentDescription("left in book", substring = true)).assertDoesNotExist()
    }

    @Test
    fun `chaptered audio still offers and advances to the next file`() {
        val controls = RecordingControls()
        show(inFirstChapter.copy(positionMs = 250_000, chapters = tracks[0].audioTimeline!!.chapters), controls)
        compose.onNodeWithContentDescription("Next").assertIsEnabled().performClick()
        compose.runOnIdle { assertEquals(listOf(1), controls.trackChanges) }
        compose.onNodeWithText("Chapters").performClick()
        compose.onNodeWithText("b").performClick()
        compose.runOnIdle { assertEquals(listOf(1, 1), controls.trackChanges) }
    }

    @Test
    fun `multi-track audio without embedded chapters shows the track title instead of track numbers`() {
        val multi = listOf(
            ApiJson.decodeFromString<Asset>("""{"id":"t1","filename":"Chapter 01 - The Boy Who Lived.mp3","media_type":"audio/mpeg","format":"mp3","content_url":"/c/t1","position":0,"audio_timeline":{"duration_seconds":1800,"chapters":[]}}"""),
            ApiJson.decodeFromString<Asset>("""{"id":"t2","filename":"Chapter 02 - The Vanishing Glass.mp3","media_type":"audio/mpeg","format":"mp3","content_url":"/c/t2","position":1,"audio_timeline":{"duration_seconds":1200,"chapters":[]}}"""),
        )
        val multiBook = Publication("p2", "Philosopher's Stone", bookType = BookType.AUDIOBOOK, assets = multi)
        show(PlaybackSnapshot(publication = multiBook, tracks = multi, positionMs = 72_000, durationMs = 1_800_000), RecordingControls())
        compose.onNodeWithText("Chapter 01 - The Boy Who Lived").assertExists()
        compose.onNodeWithText("Track 1 of 2").assertDoesNotExist()
        compose.onNodeWithContentDescription("Book position 1:12").assert(hasText("1:12"))
        compose.onNodeWithContentDescription("48:48 left in book").assert(hasText("-48:48"))
        compose.onNodeWithText("Tracks").performClick()
        compose.onNodeWithText("Chapter 02 - The Vanishing Glass").assertExists()
    }

    @Test
    fun `a drag held across a chapter change seeks inside the chapter it started in`() {
        val controls = RecordingControls()
        val state = show(inFirstChapter.copy(chapters = tracks[0].audioTimeline!!.chapters), controls)
        val slider = compose.onNodeWithContentDescription("Position")
        slider.performTouchInput { down(center) }
        slider.performTouchInput { moveTo(centerLeft.copy(x = width * 0.75f)) }
        compose.waitForIdle()
        state.value = state.value.copy(positionMs = 210_000)
        compose.waitForIdle()
        slider.performTouchInput { moveTo(centerLeft.copy(x = width * 0.9f)) }
        slider.performTouchInput { up() }
        compose.waitForIdle()

        val (trackIndex, positionMs) = controls.seeks.single()
        assertEquals(0, trackIndex)
        assertTrue("sought $positionMs", positionMs in 150_000..200_000)
    }

    @Test
    fun `without chapters the scrubber spans the track`() {
        show(inFirstChapter.copy(tracks = listOf(track("a", 0, null)), positionMs = 60_000), RecordingControls())
        compose.onNodeWithContentDescription("Position")
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "1:00 of 10:00"))
        compose.onNodeWithText("1:00").assertExists()
        compose.onNodeWithText("-9:00").assertExists()
        compose.onNodeWithText("Chapter length", substring = true).assertDoesNotExist()
    }

    @Test
    fun `swiping up narrows the ruler and releasing seeks once`() {
        val controls = RecordingControls()
        show(inFirstChapter.copy(positionMs = 100_000, chapters = tracks[0].audioTimeline!!.chapters), controls)
        val slider = compose.onNodeWithContentDescription("Position")

        slider.performTouchInput {
            down(center)
            moveTo(center.copy(y = -3f * height))
        }
        compose.onNodeWithText("Precise seek · 1:40").assertIsDisplayed()
        assertTrue(controls.seeks.isEmpty())
        slider.performTouchInput { moveTo(center.copy(x = width * 0.75f, y = -3f * height)) }
        compose.waitForIdle()
        assertTrue(controls.seeks.isEmpty())
        slider.performTouchInput { up() }

        val (trackIndex, positionMs) = controls.seeks.single()
        assertEquals(0, trackIndex)
        assertTrue("sought $positionMs", positionMs in 111_000..115_000)
        compose.onNodeWithText("Precise seek", substring = true).assertDoesNotExist()
    }

    @Test
    fun `cancelling precise scrubbing leaves the listening position alone`() {
        val controls = RecordingControls()
        show(inFirstChapter.copy(positionMs = 100_000, chapters = tracks[0].audioTimeline!!.chapters), controls)
        val slider = compose.onNodeWithContentDescription("Position")
        slider.performTouchInput {
            down(center)
            moveTo(center.copy(y = -3f * height))
        }
        compose.onNodeWithText("Precise seek · 1:40").assertIsDisplayed()
        slider.performTouchInput { cancel() }

        compose.onNodeWithText("Precise seek", substring = true).assertDoesNotExist()
        assertTrue(controls.seeks.isEmpty())
        compose.onNodeWithContentDescription("Book position 1:40").assert(hasText("1:40"))
    }

    @Test
    @Config(qualifiers = "w320dp-h450dp")
    fun `all player controls fit in a short portrait window`() {
        showControlsInViewport()
    }

    @Test
    @Config(qualifiers = "w640dp-h320dp-land")
    fun `all player controls fit in a landscape window`() {
        showControlsInViewport()
    }

    @Test
    @Config(qualifiers = "w320dp-h450dp")
    fun `all player controls fit with larger text`() {
        RuntimeEnvironment.setFontScale(1.6f)
        showControlsInViewport()
    }

    private fun showControlsInViewport() {
        compose.setContent {
            ShelfarrTheme(AppearanceMode.LIGHT) {
                PlayerRoute(
                    PlayerState.Active("This audiobook plays from the download on your device."),
                    inFirstChapter.copy(chapters = tracks[0].audioTimeline!!.chapters),
                    SyncStatus.Saved, null, RecordingControls(), {}, {}, {}, {}, {},
                )
            }
        }
        for (control in listOf("Back", "Position", "Play", "Previous", "Back 15 seconds", "Forward 30 seconds", "Next")) {
            compose.onNodeWithContentDescription(control).assertIsDisplayed()
        }
        compose.onNodeWithText("1.0×").assertIsDisplayed()
        for (control in listOf("Sleep", "Chapters")) {
            compose.onNode(hasText(control) or hasContentDescription(control)).assertIsDisplayed()
        }
        compose.onNodeWithText("Go to time").assertDoesNotExist()
    }
}
