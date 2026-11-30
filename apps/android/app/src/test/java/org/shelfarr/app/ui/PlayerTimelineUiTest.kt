package org.shelfarr.app.ui

import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.assertIsEnabled
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.shelfarr.app.core.ApiJson
import org.shelfarr.app.core.Asset
import org.shelfarr.app.core.AudioChapter
import org.shelfarr.app.core.BookType
import org.shelfarr.app.core.Publication
import org.shelfarr.app.playback.PlaybackSnapshot
import org.shelfarr.app.ui.player.PlayerContent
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
        compose.onNodeWithText("2:30").assertExists()
        compose.onNodeWithText("-0:50").assertExists()
        compose.onNodeWithText("Chapter length 3:20").assertExists()
        compose.onNodeWithText("Book position 2:30").assertExists()
        compose.onNodeWithText("27:30 left in book").assertExists()
        compose.onNodeWithContentDescription("Position")
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "2:30 of 3:20 in The Vestibule"))
    }

    @Test
    fun `whole-book time left is hidden while a later track's length is unknown`() {
        val unknown = listOf(tracks[0], track("b", 1, null))
        show(inFirstChapter.copy(tracks = unknown, chapters = tracks[0].audioTimeline!!.chapters), RecordingControls())
        compose.onNodeWithText("-0:50").assertExists()
        compose.onNodeWithText("left in book", substring = true).assertDoesNotExist()
    }

    @Test
    fun `chaptered audio still offers and advances to the next file`() {
        val controls = RecordingControls()
        show(inFirstChapter.copy(positionMs = 250_000, chapters = tracks[0].audioTimeline!!.chapters), controls)
        compose.onNodeWithContentDescription("Next").performScrollTo().assertIsEnabled().performClick()
        compose.runOnIdle { assertEquals(listOf(1), controls.trackChanges) }
        compose.onNodeWithText("Chapters").performScrollTo().performClick()
        compose.onNodeWithText("b.m4b").performClick()
        compose.runOnIdle { assertEquals(listOf(1, 1), controls.trackChanges) }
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
    fun `go to time seeks to an exact place in the chapter and refuses one past its end`() {
        val controls = RecordingControls()
        show(inFirstChapter.copy(positionMs = 250_000, chapters = tracks[0].audioTimeline!!.chapters), controls)
        compose.onNodeWithText("Go to time").performScrollTo().performClick()
        compose.onNodeWithText("From chapter start").performClick()
        compose.onNodeWithText("Time (M:SS or H:MM:SS)").performTextInput("6:41")
        compose.onNodeWithText("That's past the end of this chapter (6:40).").assertExists()
        compose.onNodeWithText("Go").assertIsNotEnabled()
        compose.onNodeWithText("Time (M:SS or H:MM:SS)").performTextReplacement("1:05")
        compose.onNodeWithText("Go").assertIsEnabled().performClick()
        assertEquals(listOf(0 to 265_000L), controls.seeks)
    }

    @Test
    fun `go to time can measure from the start of the file instead`() {
        val controls = RecordingControls()
        show(inFirstChapter.copy(positionMs = 250_000, chapters = tracks[0].audioTimeline!!.chapters), controls)
        compose.onNodeWithText("Go to time").performScrollTo().performClick()
        compose.onNodeWithText("From file start").performClick()
        compose.onNodeWithText("Time (M:SS or H:MM:SS)").performTextInput("1:05")
        compose.onNodeWithText("Go").performClick()
        assertEquals(listOf(0 to 65_000L), controls.seeks)
    }

    @Test
    fun `39 minutes 56 seconds seeks from the book start and the player shows where it landed`() {
        val audio = track("a", 0, """{"duration_seconds":34432.252,"chapters":[
            {"title":"Introduction","start_seconds":1357.206,"end_seconds":3005.266}]}""")
        val controls = RecordingControls()
        val state = show(inFirstChapter.copy(tracks = listOf(audio), positionMs = 1_500_000,
            durationMs = 34_432_252, chapters = audio.audioTimeline!!.chapters), controls)
        compose.onNodeWithText("Go to time").performScrollTo().performClick()
        compose.onNodeWithText("Time (M:SS or H:MM:SS)").performTextInput("39:56")
        compose.onNodeWithText("Go").assertIsEnabled().performClick()
        assertEquals(listOf(0 to 2_396_000L), controls.seeks)
        state.value = state.value.copy(positionMs = controls.seeks.single().second)
        compose.onNodeWithText("Book position 39:56").assertExists()
        compose.onNodeWithText("17:18").assertExists()
        compose.onNodeWithText("Introduction").assertExists()
    }

    @Test
    fun `a time measured from the book start can seek into the next file`() {
        val controls = RecordingControls()
        val state = show(inFirstChapter.copy(durationMs = 610_000), controls)
        compose.onNodeWithText("Go to time").performScrollTo().performClick()
        compose.onNodeWithText("Time (M:SS or H:MM:SS)").performTextInput("11:05")
        compose.onNodeWithText("Go").assertIsEnabled().performClick()
        assertEquals(listOf(1 to 65_000L), controls.seeks)
        state.value = state.value.copy(trackIndex = 1, positionMs = 65_000, durationMs = 1_200_000)
        compose.onNodeWithText("Book position 11:05").assertExists()
    }

    @Test
    fun `go to time starts with file time when an earlier file length is missing`() {
        val controls = RecordingControls()
        val unknown = listOf(track("a", 0, null), tracks[1])
        show(inFirstChapter.copy(tracks = unknown, trackIndex = 1, durationMs = 1_200_000), controls)
        compose.onNodeWithText("File position 2:30").assertExists()
        compose.onNodeWithText("Go to time").performScrollTo().performClick()
        compose.onNodeWithText("Time (M:SS or H:MM:SS)").performTextInput("1:05")
        compose.onNodeWithText("Go").assertIsEnabled().performClick()
        assertEquals(listOf(1 to 65_000L), controls.seeks)
    }
}
