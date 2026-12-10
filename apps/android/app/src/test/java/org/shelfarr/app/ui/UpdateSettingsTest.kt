package org.shelfarr.app.ui

import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.shelfarr.app.core.Me
import org.shelfarr.app.core.ServerAddress
import org.shelfarr.app.core.Session
import org.shelfarr.app.playback.AudiobookResumeSettings
import org.shelfarr.app.ui.settings.SettingsScreen
import org.shelfarr.app.ui.settings.UpdateActions
import org.shelfarr.app.ui.theme.AppearanceMode
import org.shelfarr.app.ui.theme.ShelfarrTheme
import org.shelfarr.app.update.InstallRequest
import org.shelfarr.app.update.UpdateRelease
import org.shelfarr.app.update.UpdateState

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w393dp-h852dp-xxhdpi")
class UpdateSettingsTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val server = (ServerAddress.parse("https://books.example.org") as ServerAddress.ParseResult.Valid).address
    private val session = Session(server, Me("1", "Ada Reader", "ada"), "fixture")
    private val release = UpdateRelease(
        "development", "org.shelfarr.app.debug", 3, "0.1.2-debug",
        "https://updates.example.org/downloads/shelfarr-3.apk".toHttpUrl(), 41_300_000, "0".repeat(64), null, null,
    )

    private class Recorder(var playing: Boolean = true) : UpdateActions {
        val installs = mutableListOf<Boolean>()
        var checks = 0
        override fun check() {
            checks++
        }
        override fun install(pausePlayback: Boolean): InstallRequest {
            installs += pausePlayback
            return if (playing && !pausePlayback) InstallRequest.PLAYBACK_ACTIVE else InstallRequest.STARTED
        }
    }

    private fun render(state: UpdateState, actions: UpdateActions) = compose.setContent {
        ShelfarrTheme(AppearanceMode.LIGHT) {
            SettingsScreen(session, AppearanceMode.SYSTEM, "0.1.1-debug", false, {}, {}, update = state, updateActions = actions)
        }
    }

    @Test
    fun `installing while listening asks before pausing, and Not now leaves audio alone`() {
        val actions = Recorder()
        render(UpdateState.Ready(release), actions)
        compose.onNodeWithText("Install update").performClick()
        compose.onNodeWithText("Pause listening to update?").assertExists()
        compose.onNodeWithText("Not now").performClick()
        compose.onAllNodesWithText("Pause listening to update?").assertCountEquals(0)
        assertEquals(listOf(false), actions.installs)

        compose.onNodeWithText("Install update").performClick()
        compose.onNodeWithText("Pause and install").performClick()
        assertEquals(listOf(false, false, true), actions.installs)
    }

    @Test
    fun `installing with nothing playing goes straight to Android`() {
        val actions = Recorder(playing = false)
        render(UpdateState.Ready(release), actions)
        compose.onNodeWithText("Install update").performClick()
        compose.onAllNodesWithText("Pause listening to update?").assertCountEquals(0)
        assertEquals(listOf(false), actions.installs)
    }

    @Test
    fun `the app is named as a beta build and Settings says it is an early test build`() {
        render(UpdateState.Disabled, Recorder())
        assertEquals("Shelfarr Beta", compose.activity.getString(org.shelfarr.app.R.string.app_name))
        compose.onNodeWithText("About this app").performScrollTo().assertExists()
        compose.onNodeWithText("Shelfarr Beta").performScrollTo().assertExists()
        compose.onNodeWithText("Version 0.1.1-debug").performScrollTo().assertExists()
        compose.onNodeWithText("Early beta build under active development. Expect bugs and rough edges.").performScrollTo().assertExists()
    }

    @Test
    fun `a manual check is offered when up to date`() {
        val actions = Recorder()
        render(UpdateState.Idle(lastCheckedAtMs = System.currentTimeMillis()), actions)
        compose.onNodeWithText("Check for updates").performScrollTo().performClick()
        assertEquals(1, actions.checks)
    }

    @Test
    fun `the Updates section stays in place through a check and download`() {
        var update by mutableStateOf<UpdateState>(UpdateState.Idle())
        val actions = object : UpdateActions {
            override fun check() {
                update = UpdateState.Idle(checking = true)
            }
        }
        compose.setContent {
            ShelfarrTheme(AppearanceMode.LIGHT) {
                SettingsScreen(session, AppearanceMode.SYSTEM, "0.1.1-debug", false, {}, {},
                    update = update, updateActions = actions)
            }
        }
        val heading = compose.onNodeWithText("Updates")
        val top = heading.fetchSemanticsNode().boundsInRoot.top
        compose.onNodeWithText("Check for updates").performClick()
        compose.onNodeWithText("Checking for updates…").assertExists()
        assertEquals(top, heading.fetchSemanticsNode().boundsInRoot.top)

        compose.runOnIdle { update = UpdateState.Downloading(release, 12_000) }
        compose.onNodeWithText("Downloading update").assertExists()
        assertEquals(top, heading.fetchSemanticsNode().boundsInRoot.top)

        compose.runOnIdle { update = UpdateState.Ready(release) }
        compose.onNodeWithText("Install update").assertExists()
        assertEquals(top, heading.fetchSemanticsNode().boundsInRoot.top)
    }

    @Test
    fun `a check can't be started twice`() {
        render(UpdateState.Idle(checking = true), Recorder())
        compose.onNodeWithText("Checking for updates…").performScrollTo().assertExists()
        compose.onNodeWithText("Check for updates").performScrollTo().assertIsNotEnabled()
    }

    @Test
    fun `a build without a feed shows no update controls`() {
        render(UpdateState.Disabled, Recorder())
        compose.onAllNodesWithText("Check for updates").assertCountEquals(0)
        compose.onAllNodesWithText("Updates").assertCountEquals(0)
    }

    @Test
    fun `the Settings tab carries a quiet badge only while an update is on offer`() {
        fun shell(badged: Boolean) = compose.setContent {
            ShelfarrTheme(AppearanceMode.LIGHT) {
                val navController = androidx.navigation.compose.rememberNavController()
                MainShellLayout(navController, miniPlayer = null, badges = if (badged) setOf(SETTINGS) else emptySet()) {
                    screen(HOME) { Box { Text("Home screen") } }
                    screen(LIBRARY) { Box { Text("Library screen") } }
                    screen(SETTINGS) { Box { Text("Settings screen") } }
                }
            }
        }
        val badge = SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Update available")
        shell(badged = true)
        compose.onAllNodes(badge).assertCountEquals(1)
        compose.onNodeWithText("Home screen").assertExists()
    }

    @Test
    fun `automatic downloads are off until switched on, and say installing waits`() {
        val changes = mutableListOf<Boolean>()
        val actions = object : UpdateActions {
            override fun setAutoDownload(enabled: Boolean) {
                changes += enabled
            }
        }
        var enabled by androidx.compose.runtime.mutableStateOf(false)
        compose.setContent {
            ShelfarrTheme(AppearanceMode.LIGHT) {
                SettingsScreen(
                    session, AppearanceMode.SYSTEM, "0.1.1-debug", false, {}, {},
                    update = UpdateState.Idle(), updateActions = actions, autoDownloadUpdates = enabled,
                )
            }
        }
        compose.onNodeWithText("Download updates automatically").performScrollTo().assertExists()
        compose.onNodeWithText("On Wi-Fi and other unmetered networks. Installing always waits for you.").assertExists()
        compose.onNode(SemanticsMatcher.expectValue(SemanticsProperties.ToggleableState, androidx.compose.ui.state.ToggleableState.Off)).assertExists()
        compose.onNodeWithText("Download updates automatically").performClick()
        assertEquals(listOf(true), changes)
        enabled = true
        compose.onNode(SemanticsMatcher.expectValue(SemanticsProperties.ToggleableState, androidx.compose.ui.state.ToggleableState.On)).assertExists()
    }

    @Test
    fun `a build without updates shows no automatic download choice`() {
        render(UpdateState.Disabled, UpdateActions.None)
        compose.onAllNodesWithText("Download updates automatically").assertCountEquals(0)
    }

    @Test
    fun `resume settings adjust each rewind independently and can turn one off`() {
        var playback by mutableStateOf(AudiobookResumeSettings())
        compose.setContent {
            ShelfarrTheme(AppearanceMode.LIGHT) {
                SettingsScreen(
                    session, AppearanceMode.SYSTEM, "0.1.1-debug", false, {}, {},
                    audiobookResume = playback, onAudiobookResume = { playback = it },
                )
            }
        }
        compose.onNodeWithContentDescription("After a pause over 30 seconds").performScrollTo()
            .performSemanticsAction(SemanticsActions.SetProgress) { it(0f) }
        compose.onNodeWithText("Off").assertExists()
        compose.onNodeWithContentDescription("When reopening a book").performScrollTo()
            .performSemanticsAction(SemanticsActions.SetProgress) { it(8f) }
        compose.onNodeWithText("8 seconds").assertExists()
        compose.runOnIdle { assertEquals(AudiobookResumeSettings(afterPauseSeconds = 0, onReopenSeconds = 8), playback) }
    }
}
