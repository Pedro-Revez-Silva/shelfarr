package org.shelfarr.app.find

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.PixelCopy
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.ComposeTimeoutException
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isRoot
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onLast
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performTextInput
import androidx.lifecycle.ViewModelProvider
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.readium.r2.navigator.epub.EpubNavigatorFragment
import org.readium.r2.shared.publication.Locator
import org.shelfarr.app.R
import org.shelfarr.app.ShelfarrApplication
import org.shelfarr.app.core.ActivityTime
import org.shelfarr.app.core.ApiJson
import org.shelfarr.app.core.LocalProgress
import org.shelfarr.app.core.RequestAccess
import org.shelfarr.app.core.RequestScopes
import org.shelfarr.app.core.RequestStage
import org.shelfarr.app.core.SessionState
import org.shelfarr.app.reader.ReaderActivity
import org.shelfarr.app.reader.ReaderState
import org.shelfarr.app.reader.ReaderViewModel
import org.shelfarr.app.ui.MainActivity

@RunWith(AndroidJUnit4::class)
class RealServerRequestTest {
    @get:Rule val compose = createEmptyComposeRule()

    private val app = ApplicationProvider.getApplicationContext<ShelfarrApplication>()
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val arguments = InstrumentationRegistry.getArguments()
    private val container get() = app.container
    private val server: String? = arguments.getString("shelfarrRealServer")
    private val ebook = Wanted(
        arguments.getString("shelfarrRealQuery") ?: "A Modest Proposal",
        arguments.getString("shelfarrRealTitle") ?: "A Modest Proposal",
        arguments.getString("shelfarrRealAuthor") ?: "Jonathan Swift",
    )
    private val audiobook = Wanted(
        arguments.getString("shelfarrRealAudioQuery") ?: "Modest Proposal",
        arguments.getString("shelfarrRealAudioTitle") ?: "Modest Proposal",
        arguments.getString("shelfarrRealAudioAuthor") ?: "Jonathan Swift",
    )
    private val trackSeconds = arguments.getString("shelfarrRealTrackSeconds")?.toLong()
    private val bodyStart = arguments.getString("shelfarrRealBodyStart") ?: "It is a melancholy object"
    private val readyTimeoutMs = (arguments.getString("shelfarrRealReadyTimeoutSeconds")?.toLong() ?: 600L) * 1_000
    private var armed = false
    private var fullScreenHint: String? = null

    @Before
    fun setUp() {
        assumeTrue("Needs an isolated acceptance server (-e shelfarrRealServer)", server != null)
        val qemu = listOf("ro.kernel.qemu", "ro.boot.qemu").map { shell("getprop $it").trim() }
        assertTrue(
            "Emulator only: refusing on ${Build.FINGERPRINT} (hardware ${Build.HARDWARE}, qemu $qemu)",
            "1" in qemu && Build.HARDWARE in setOf("ranchu", "goldfish"),
        )
        val host = server?.let { runCatching { java.net.URI(it).host }.getOrNull() }
        assertTrue("An isolated server on 127.0.0.1, localhost or 10.0.2.2 only, not $server", host in setOf("127.0.0.1", "localhost", "10.0.2.2"))
        armed = true
        evidence("armed on ${Build.FINGERPRINT} for $server")
        signOut()
        fullScreenHint = shell("settings get secure $FULL_SCREEN_HINT").trim()
        shell("settings put secure $FULL_SCREEN_HINT confirmed")
    }

    @After
    fun tearDown() {
        if (!armed) return
        runBlocking { container.playback.stop() }
        finishActivities()
        runBlocking { container.sessions.signedIn?.let { runCatching { container.currentAccount()?.api?.revoke(it.server) } } }
        signOut()
        val previous = fullScreenHint ?: return
        if (previous.isEmpty() || previous == "null") shell("settings delete secure $FULL_SCREEN_HINT")
        else shell("settings put secure $FULL_SCREEN_HINT $previous")
    }

    private fun signOut() {
        runBlocking {
            container.currentAccount()?.let { account ->
                account.close()
                container.epubCache.clear(account.session.accountKey)
                account.directory.deleteRecursively()
            }
        }
        container.sessions.clear()
    }

    @Test
    fun connectFindRequestAndReadARealBook() {
        app.startActivity(launcherIntent())
        awaitCondition("the app opened") { appInFront() }
        try {
            connect()
            allowRequesting()
            val publication = findAndRequestOnce(ebook, "ebook", "Read now")
            read(publication)
        } catch (failure: Throwable) {
            failureEvidence()
            throw failure
        }
    }

    @Test
    fun connectFindRequestAndListenToARealAudiobook() {
        app.startActivity(launcherIntent())
        awaitCondition("the app opened") { appInFront() }
        try {
            connect()
            allowRequesting()
            val publication = findAndRequestOnce(audiobook, "audiobook", "Listen now")
            listen(publication)
        } catch (failure: Throwable) {
            failureEvidence()
            throw failure
        }
    }

    private data class Wanted(val query: String, val title: String, val author: String)

    private fun launcherIntent() =
        Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER).setClass(app, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)

    private fun failureEvidence() {
        if (!appInFront()) {
            evidence("failure: the app was not in front; no display saved")
            return
        }
        runCatching {
            val code = Regex("\\b[A-Z0-9]{4}-[A-Z0-9]{4}\\b")
            val nodes = compose.onAllNodes(SemanticsMatcher("any") { true }).fetchSemanticsNodes()
            var showsCode = false
            nodes.forEach { node ->
                val texts = node.config.getOrElseNullable(SemanticsProperties.Text) { null }.orEmpty().map { it.text } +
                    node.config.getOrElseNullable(SemanticsProperties.ContentDescription) { null }.orEmpty()
                texts.filter(String::isNotBlank).forEach { text ->
                    if (code.containsMatchIn(text) || text.startsWith("Confirmation code") || text.startsWith("Code ")) showsCode = true
                    evidence("failure screen: ${code.replace(text, "[code]").let { if (it.startsWith("Confirmation code") || it.startsWith("Code ")) "[code]" else it }}")
                }
            }
            if (showsCode) evidence("failure display not saved: it shows an approval code") else displayCapture("real-failure-display.png", reader = false)
        }.onFailure { evidence("failure evidence unavailable: $it") }
    }

    private fun connect() {
        waitForText("Server address")
        compose.onNode(hasSetTextAction()).performTextInput(requireNotNull(server))
        compose.onNodeWithText("Allow local HTTP").performClick()
        capture("real-connect-address.png")
        compose.onNode(hasSetTextAction()).performImeAction()
        awaitCondition("the device approval screen or the browser", 30_000) {
            !appInFront() || runCatching { compose.onAllNodesWithText("Approve this device").fetchSemanticsNodes().isNotEmpty() }.getOrDefault(false)
        }
        awaitCondition("the server's approval of this device", 300_000) { container.sessions.session.value is SessionState.SignedIn }
        bringAppToFront()
        val session = requireNotNull(container.sessions.signedIn)
        assertEquals(server, session.server.toString().removeSuffix("/"))
        assertEquals("acceptance_reader", session.user.username)
        assertFalse("a new connection reads and listens only: ${session.scopes}", session.canRequest)
        assertEquals(RequestScopes.BASE.sorted(), session.scopes.sorted())
        evidence("signed in as ${session.user.username} scopes=${session.scopes}")
    }

    private fun allowRequesting() {
        waitForText("Find")
        compose.onAllNodesWithText("Find").onLast().performClick()
        compose.waitUntil(30_000) { compose.onAllNodes(hasTestTag("find-explainer-action")).fetchSemanticsNodes().isNotEmpty() }
        waitForText("Allow requesting")
        assertTrue("no searching before approval", compose.onAllNodes(hasTestTag("find-query")).fetchSemanticsNodes().isEmpty())
        capture("real-find-allow-requesting.png")
        val before = requireNotNull(container.sessions.signedIn)
        val services = requireNotNull(container.currentAccount())
        compose.onNodeWithTag("find-explainer-action").performClick()
        runCatching { compose.onNodeWithTag("find-explainer-action").performClick() }
        awaitCondition("requesting approved on the server", 300_000) { container.requesting.state.value == RequestAccess.Allowed }
        bringAppToFront()
        val after = requireNotNull(container.sessions.signedIn)
        assertEquals(before.accountKey, after.accountKey)
        assertNotEquals("a replacement credential", before.accessToken, after.accessToken)
        assertTrue(after.canRequest)
        assertSame("the account's services are kept, not rebuilt", services, container.currentAccount())
        evidence("requesting allowed in place; scopes=${after.scopes}")
    }

    private fun findAndRequestOnce(wanted: Wanted, format: String, ready: String): String {
        val (query, title, author) = wanted
        val prefix = if (format == "ebook") "real" else "real-$format"
        compose.waitUntil(30_000) { compose.onAllNodes(hasTestTag("find-query")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("find-query").performTextInput(query)
        compose.onNodeWithTag("find-submit").performClick()
        val result = SemanticsMatcher("a result for $title by $author") { node ->
            val tag = node.config.getOrElseNullable(SemanticsProperties.TestTag) { null }
            val texts = node.config.getOrElseNullable(SemanticsProperties.Text) { null }.orEmpty().map { it.text }
            tag?.startsWith("result:") == true && title in texts && texts.any { author in it }
        }
        compose.waitUntil(90_000) { compose.onAllNodes(result).fetchSemanticsNodes().isNotEmpty() }
        capture("$prefix-find-results.png")
        val chosen = compose.onAllNodes(result).onFirst()
        evidence("chose ${chosen.fetchSemanticsNode().config[SemanticsProperties.TestTag]}")
        chosen.performClick()
        waitForText("Choose formats")
        compose.onNodeWithTag("format:$format").performClick()
        capture("$prefix-request-format.png")
        compose.onNodeWithTag("request-submit").performClick()
        runCatching { compose.onNodeWithTag("request-submit").performClick() }
        compose.waitUntil(30_000) { compose.onAllNodes(hasTestTag("request-stage")).fetchSemanticsNodes().isNotEmpty() }

        val seen = mutableListOf<String>()
        val deadline = SystemClock.elapsedRealtime() + readyTimeoutMs
        while (SystemClock.elapsedRealtime() < deadline) {
            val stage = compose.onAllNodes(hasTestTag("request-stage")).fetchSemanticsNodes().firstOrNull()
                ?.config?.getOrElseNullable(SemanticsProperties.Text) { null }?.joinToString(" — ") { it.text }
            if (stage != null && stage != seen.lastOrNull()) {
                seen += stage
                evidence("stage: $stage")
                capture("$prefix-request-stage-${seen.size}.png")
                for (stop in listOf("No copy found yet", "Available to buy", "Stopped", "Finished", "Waiting for the server's admin")) {
                    assertFalse("the request ended at \"$stage\"", stage.startsWith(stop))
                }
            }
            if (compose.onAllNodesWithText(ready).fetchSemanticsNodes().isNotEmpty()) break
            SystemClock.sleep(250)
        }
        assertTrue("$ready offered after $seen", compose.onAllNodesWithText(ready).fetchSemanticsNodes().isNotEmpty())
        capture("real-request-ready-$format.png")

        val account = requireNotNull(container.currentAccount())
        val mine = runBlocking { account.api.requests(account.session.server) }.filter { it.title == title || it.title.equals(title, ignoreCase = true) }
        assertEquals("one request for the title despite two taps: $mine", 1, mine.size)
        val request = mine.single()
        assertEquals(RequestStage.AVAILABLE, request.stage)
        evidence("request ${request.id} ${request.stage} publication=${request.publicationId}; stages seen $seen")
        return requireNotNull(request.publicationId)
    }

    private fun read(publication: String) {
        val account = requireNotNull(container.currentAccount())
        val item = runBlocking { account.publication(publication) }
        val epub = item.assets.single { it.format == "epub" }
        evidence("publication ${item.title} by ${item.author}: ${epub.filename} ${epub.sizeBytes} bytes")
        compose.onNodeWithText("Read now").performClick()

        val reader = awaitReader(null)
        awaitCondition("the EPUB's text loaded", 60_000) { evaluate(reader, "document.body ? document.body.innerHTML.length : 0").toIntOrNull()?.let { it > 0 } == true }
        awaitCondition("the opening page laid out") { shown(reader)?.locations?.position != null }
        val opening = shown(reader)!!
        assertTrue("reader state ${readerState(reader)}", readerState(reader) is ReaderState.Ready)
        evidence("opening ${opening.toJSON()}")
        coverScreenshot(reader, "real-read-opening.png")

        var previous = opening
        var turns = 0
        while (!pageText(reader).first.startsWith(bodyStart)) {
            assertTrue("reached \"$bodyStart\" within $MAX_TURNS_TO_BODY page turns", turns < MAX_TURNS_TO_BODY)
            tapRightEdge(reader)
            turns++
            val before = previous
            awaitCondition("page turn $turns") { shown(reader).let { it != null && it != before && it.after(before) } }
            awaitCondition("page turn $turns laid out") { pageText(reader).first.isNotEmpty() || shown(reader)?.href?.toString()?.endsWith("wrap0000.xhtml") == true }
            previous = shown(reader)!!
            evidence("turn $turns ${previous.toJSON()} first=\"${pageText(reader).first}\"")
        }
        val body = shown(reader)!!
        val bodyPage = pageText(reader)
        assertTrue("the book's own words: ${evaluate(reader, "document.body.innerText.length")}", evaluate(reader, "document.body.innerText").contains(bodyStart))
        readerScreenshot(reader, "real-read-body.png")

        val tappedAt = System.currentTimeMillis()
        tapRightEdge(reader)
        awaitCondition("the next page of the text") { shown(reader).let { it != null && it != body && it.after(body) } }
        awaitCondition("the next page's words on screen") { pageText(reader).let { it.first.isNotEmpty() && it != bodyPage } }
        val turned = shown(reader)!!
        val turnedPage = pageText(reader)
        assertEquals("still in the body text", body.href, turned.href)
        assertTrue("inside the chapter: ${turned.locations}", (turned.locations.progression ?: 0.0) > 0.0)
        assertFalse(turnedPage.first.startsWith(bodyStart))

        val sync = account.progress.sync(publication)
        awaitCondition("the turned page saved to the server", 60_000) {
            val saved = runCatching { runBlocking { account.api.progress(account.session.server, publication) } }.getOrNull()
            saved != null && saved.assetId == epub.id && saved.locator == place(turned) &&
                (ActivityTime.parse(saved.observedAt) ?: 0L) >= tappedAt && !runBlocking { sync.snapshot() }.hasUnsyncedChanges
        }
        val saved = runBlocking { account.api.progress(account.session.server, publication) }!!
        evidence("turned ${turned.toJSON()} page=$turnedPage; server version=${saved.version} observed_at=${saved.observedAt} locator=${saved.locator}")
        readerScreenshot(reader, "real-read-turned.png")

        press(reader, KeyEvent.KEYCODE_BACK)
        awaitCondition("the reader closed") { resumedReader() == null }
        waitForText("Read now")
        compose.onNodeWithText("Read now").performClick()
        val reopened = awaitReader(reader)
        awaitCondition("the saved page's words shown again", 60_000) { pageText(reopened) == turnedPage }
        assertEquals(place(turned), place(shown(reopened)!!))
        evidence("reopened ${shown(reopened)!!.toJSON()} page=${pageText(reopened)}")
        readerScreenshot(reopened, "real-read-reopened.png")
        press(reopened, KeyEvent.KEYCODE_BACK)
        awaitCondition("the reopened reader closed") { resumedReader() == null }
    }

    private data class Paused(val assetId: String, val positionSeconds: Double, val observedAt: Long, val version: Int) {
        val ms: Long get() = Math.round(positionSeconds * 1_000)
    }

    private fun listen(publication: String) {
        val account = requireNotNull(container.currentAccount())
        val server = account.session.server
        val item = runBlocking { account.publication(publication) }
        val tracks = item.audioAssets
        assertTrue("audio files in ${item.assets}", tracks.isNotEmpty())
        evidence("publication ${item.title} by ${item.author}: ${tracks.joinToString { "${it.id} ${it.filename} ${it.mediaType} ${it.sizeBytes} bytes" }}")
        assertNull("no place saved before listening", runBlocking { account.api.progress(server, publication) })
        val first = tracks.first()
        val playback = container.playback
        val sync = account.progress.sync(publication)

        compose.onNodeWithText("Listen now").performClick()
        awaitUi("the acquired audiobook decoding and advancing", 90_000) {
            val now = playback.snapshot.value
            now.publication?.id == publication && now.isPlaying && now.positionMs >= 2_000 && shown("Pause")
        }
        playback.snapshot.value.let { now ->
            assertEquals(tracks.map { it.id }, now.tracks.map { it.id })
            assertEquals(0, now.trackIndex)
            assertFalse("streamed from the server, not a download", now.fromDevice)
            assertNull(now.problem)
            trackSeconds?.let { assertTrue("decoded ${now.durationMs} ms; the provider lists $it s", abs(now.durationMs - it * 1_000) <= 3_000) }
            evidence("listening ${now.positionMs}ms of ${now.durationMs}ms in ${now.currentAsset?.id} fromDevice=${now.fromDevice}")
        }
        val rateFrom = playback.snapshot.value.positionMs
        val rateAt = SystemClock.elapsedRealtime()
        awaitUi("six seconds of playback", 20_000) { SystemClock.elapsedRealtime() - rateAt >= 6_000 }
        val rate = (playback.snapshot.value.positionMs - rateFrom).toDouble() / (SystemClock.elapsedRealtime() - rateAt)
        evidence("playback rate ${"%.2f".format(rate)} (position over elapsed time)")
        assertTrue("playing in real time, not stalled or racing: $rate", rate in 0.75..1.25)
        awaitUi("${LISTEN_BEFORE_PAUSE_MS}ms heard", 60_000) { playback.snapshot.value.positionMs >= LISTEN_BEFORE_PAUSE_MS }
        playerScreenshot(item.title, playing = true, "real-listen-playing.png")

        val firstPause = pause(publication, first.id, sync, "first pause")
        playerScreenshot(item.title, playing = false, "real-listen-paused.png")

        instrumentation.sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
        waitForText("Listen now")
        assertFalse("still paused after leaving the player", playback.snapshot.value.isPlaying)
        compose.onNodeWithText("Listen now").performClick()
        awaitUi("the player shown again, paused") { compose.onAllNodesWithText("Listen now").fetchSemanticsNodes().isEmpty() && shown("Play") }
        val reshown = playback.snapshot.value
        assertTrue("reopening the screen kept the paused place: ${reshown.positionMs} vs ${firstPause.ms}", abs(reshown.positionMs - firstPause.ms) <= 300)
        assertEquals("reopening the screen saved nothing", firstPause.version, runBlocking { account.api.progress(server, publication) }?.version)
        evidence("player reopened paused at ${reshown.positionMs}ms; server still version ${firstPause.version}")
        playerScreenshot(item.title, playing = false, "real-listen-reopened-paused.png")

        compose.onNode(hasContentDescription("Play")).performClick()
        resumeFrom(publication, firstPause, sync, "play after pause", rewindMs = 0)
        awaitUi("well past the first pause", 60_000) { playback.snapshot.value.positionMs >= firstPause.ms + LISTEN_AFTER_RESUME_MS }
        val secondPause = pause(publication, first.id, sync, "second pause")
        assertTrue("${secondPause.ms} after ${firstPause.ms}", secondPause.ms > firstPause.ms)

        instrumentation.sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
        waitForText("Listen now")
        runBlocking { playback.stop() }
        assertFalse(playback.snapshot.value.isLoaded)
        SystemClock.sleep(SYNC_SETTLE_MS)
        runBlocking { account.api.progress(server, publication) }.let { saved ->
            assertEquals("stopping after the pause saved nothing new: $saved", secondPause.version, saved?.version)
        }
        capture("real-listen-request-page.png")
        val reopenedAt = System.currentTimeMillis()
        compose.onNodeWithText("Listen now").performClick()
        resumeFrom(publication, secondPause, sync, "reopened from the saved place")
        awaitUi("past the reopened place", 60_000) { playback.snapshot.value.positionMs >= secondPause.ms + LISTEN_AFTER_RESUME_MS }
        awaitUi("new listening after the reopened place saved to the server", 60_000) {
            val saved = runCatching { runBlocking { account.api.progress(server, publication) } }.getOrNull()
            saved != null && saved.assetId == first.id && (saved.positionSeconds ?: 0.0) * 1_000 > secondPause.ms &&
                (saved.observedAtEpochMs ?: 0L) >= reopenedAt
        }
        evidence("after reopening: server ${runBlocking { account.api.progress(server, publication) }}")
        playerScreenshot(item.title, playing = true, "real-listen-after-reopen.png")
        val lastPause = pause(publication, first.id, sync, "last pause")
        assertTrue(lastPause.ms > secondPause.ms)
        playerScreenshot(item.title, playing = false, "real-listen-last-paused.png")
    }

    private fun pause(publication: String, assetId: String, sync: org.shelfarr.app.core.ProgressSync, label: String): Paused {
        val account = requireNotNull(container.currentAccount())
        val tappedAt = System.currentTimeMillis()
        compose.onNode(hasContentDescription("Pause")).performClick()
        awaitUi("$label: the Pause button stopping playback") { !container.playback.snapshot.value.isPlaying && shown("Play") }
        val seenAt = System.currentTimeMillis()
        val shownMs = container.playback.snapshot.value.positionMs
        var local: LocalProgress? = null
        awaitCondition("$label: the place written on this device") {
            local = runBlocking { sync.snapshot() }
            local?.position?.assetId == assetId && (local?.observedAtEpochMs ?: 0L) >= tappedAt
        }
        val written = requireNotNull(local)
        val place = requireNotNull(written.position?.positionSeconds)
        val observed = requireNotNull(written.observedAtEpochMs)
        assertTrue("$label: activity time $observed is the pause (tapped $tappedAt, seen $seenAt)", observed in tappedAt..seenAt + 500)
        assertTrue("$label: written ${place}s, shown ${shownMs}ms", abs(place * 1_000 - shownMs) <= 300)
        var ackAt = 0L
        awaitCondition("$label: the server acknowledging exactly that place and time", 60_000) {
            val saved = runCatching { runBlocking { account.api.progress(account.session.server, publication) } }.getOrNull()
            ackAt = System.currentTimeMillis()
            saved != null && saved.assetId == assetId && abs((saved.positionSeconds ?: -1.0) - place) < 0.001 &&
                saved.observedAtEpochMs?.let { abs(it - observed) <= 1 } == true && !runBlocking { sync.snapshot() }.hasUnsyncedChanges
        }
        val saved = runBlocking { account.api.progress(account.session.server, publication) }!!
        evidence("$label: tapped $tappedAt, paused at ${shownMs}ms; written ${place}s observed $observed; server version=${saved.version} position=${saved.positionSeconds} observed_at=${saved.observedAt} updated_at=${saved.updatedAt}, seen acknowledged at $ackAt")
        return Paused(assetId, place, observed, saved.version)
    }

    private fun resumeFrom(publication: String, from: Paused, sync: org.shelfarr.app.core.ProgressSync, label: String, rewindMs: Long = REWIND_MS) {
        val account = requireNotNull(container.currentAccount())
        val playback = container.playback
        val expected = (from.ms - rewindMs).coerceAtLeast(0)
        val samples = mutableListOf<Long>()
        try {
            compose.waitUntil(60_000) {
                val now = playback.snapshot.value
                now.problem?.let { throw AssertionError("$label: playback problem $it") }
                if (now.publication?.id != publication || now.durationMs <= 0) return@waitUntil false
                samples += now.positionMs
                if (now.positionMs < from.ms) {
                    val held = runBlocking { sync.snapshot() }.position
                    assertEquals("$label: the replay is not saved on this device", from.assetId, held?.assetId)
                    assertTrue("$label: the held place stays ${from.positionSeconds}s, not ${held?.positionSeconds}s", abs((held?.positionSeconds ?: -1.0) - from.positionSeconds) < 0.001)
                }
                now.isPlaying && now.positionMs >= from.ms + 1_000
            }
        } catch (timeout: ComposeTimeoutException) {
            throw AssertionError("$label: never replayed past ${from.ms}ms: ${samples.takeLast(5)}; playback ${playback.snapshot.value}", timeout)
        }
        val lowest = samples.minOrNull()!!
        val lowestAt = samples.indexOf(lowest)
        evidence("$label: from ${from.ms}ms restarted at ${lowest}ms (expected $expected); ${samples.size} samples, first ${samples.take(4)}")
        assertTrue("$label: resume at about $expected ms, saw $lowest", lowest in (expected - 300)..(expected + 1_000))
        samples.drop(lowestAt).zipWithNext().forEach { (a, b) -> assertTrue("$label: moved back again $a -> $b", b >= a - 250) }
        if (rewindMs > 0) runBlocking { account.api.progress(account.session.server, publication) }.let { saved ->
            assertEquals("$label: the server's place was not moved by the replay", from.version, saved?.version)
        }
    }

    private fun awaitUi(description: String, timeoutMs: Long = 30_000, condition: () -> Boolean) {
        try {
            compose.waitUntil(timeoutMs) {
                for (refusal in listOf("Nothing to play", "Playback stopped")) {
                    if (compose.onAllNodesWithText(refusal, substring = true).fetchSemanticsNodes().isNotEmpty()) {
                        throw AssertionError("\"$refusal\" shown while waiting for $description")
                    }
                }
                container.playback.snapshot.value.problem?.let { throw AssertionError("Playback problem $it while waiting for $description") }
                condition()
            }
        } catch (timeout: ComposeTimeoutException) {
            throw AssertionError("Timed out waiting for $description; playback ${container.playback.snapshot.value}", timeout)
        }
    }

    private fun shown(description: String) = compose.onAllNodes(hasContentDescription(description)).fetchSemanticsNodes().isNotEmpty()

    private fun playerScreenshot(title: String, playing: Boolean, name: String) {
        compose.waitForIdle()
        assertEquals("the preparing screen is gone", 0, compose.onAllNodesWithText("Preparing audio").fetchSemanticsNodes().size)
        assertTrue("the player shows $title", compose.onAllNodesWithText(title).fetchSemanticsNodes().isNotEmpty())
        assertTrue("the ${if (playing) "Pause" else "Play"} button shown", shown(if (playing) "Pause" else "Play"))
        val slider = compose.onAllNodes(hasContentDescription("Position")).fetchSemanticsNodes().firstOrNull()
            ?.config?.getOrElseNullable(SemanticsProperties.StateDescription) { null }
        evidence("$name: slider \"$slider\"; player ${container.playback.snapshot.value.positionMs}ms playing=${container.playback.snapshot.value.isPlaying}")
        displayCapture(name, reader = false)
    }

    private fun Locator.after(other: Locator): Boolean {
        val total = locations.totalProgression
        val previous = other.locations.totalProgression
        if (total != null && previous != null && total != previous) return total > previous
        if (href != other.href) return true
        return (locations.progression ?: 0.0) > (other.locations.progression ?: 0.0)
    }

    private fun evidence(line: String) = android.util.Log.i("RealServerEvidence", line)

    private fun waitForText(text: String, timeoutMs: Long = 30_000) {
        compose.waitUntil(timeoutMs) { compose.onAllNodesWithText(text, substring = true).fetchSemanticsNodes().isNotEmpty() }
    }

    private fun appInFront(): Boolean {
        var resumed = false
        instrumentation.runOnMainSync {
            resumed = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED).isNotEmpty()
        }
        return resumed
    }

    private fun bringAppToFront() {
        if (!appInFront()) app.startActivity(launcherIntent())
        awaitCondition("the app in front again") { appInFront() }
        instrumentation.waitForIdleSync()
    }

    private fun capture(name: String) {
        val directory = outputDirectory() ?: return
        val bitmap = compose.onAllNodes(isRoot()).onLast().captureToImage().asAndroidBitmap()
        File(directory, name).outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    private fun outputDirectory(): File? =
        arguments.getString("additionalTestOutputDir")?.let(::File)?.also { check(it.isDirectory || it.mkdirs()) { "Cannot create test output directory" } }

    private fun resumedReader(): ReaderActivity? {
        var found: ReaderActivity? = null
        instrumentation.runOnMainSync {
            found = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED).filterIsInstance<ReaderActivity>().firstOrNull()
        }
        return found
    }

    private fun awaitReader(previous: ReaderActivity?): ReaderActivity {
        awaitCondition("the reader opened", 60_000) { resumedReader()?.takeIf { it !== previous } != null }
        return resumedReader()!!
    }

    private fun finishActivities() {
        instrumentation.runOnMainSync {
            Stage.values().filter { it != Stage.DESTROYED }.flatMap { ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(it) }
                .forEach { it.finish() }
        }
        instrumentation.waitForIdleSync()
    }

    private fun navigator(reader: ReaderActivity) = reader.supportFragmentManager.findFragmentById(R.id.reader_navigator) as? EpubNavigatorFragment

    private fun shown(reader: ReaderActivity): Locator? {
        val found = AtomicReference<Locator?>()
        instrumentation.runOnMainSync { found.set(navigator(reader)?.currentLocator?.value) }
        return found.get()
    }

    private fun place(locator: Locator) = ApiJson.parseToJsonElement(locator.toJSON().toString())

    private fun pageText(reader: ReaderActivity): Pair<String, String> {
        val raw = evaluate(reader, VISIBLE_TEXT)
        if (raw.isEmpty()) return "" to ""
        val resource = shown(reader)?.href?.toString()?.substringAfterLast('/') ?: return "" to ""
        val values = ApiJson.parseToJsonElement(ApiJson.parseToJsonElement(raw).jsonPrimitive.content).jsonArray.map { it.jsonPrimitive.content }
        if (!values[2].endsWith(resource)) return "" to ""
        return values[0] to values[1]
    }

    private fun evaluate(reader: ReaderActivity, script: String): String {
        val views = mutableListOf<WebView>()
        instrumentation.runOnMainSync { collectWebViews(reader.window.decorView, views) }
        val center = Rect()
        instrumentation.runOnMainSync { reader.window.decorView.getGlobalVisibleRect(center) }
        val onScreen = views.map { view ->
            val visible = Rect()
            instrumentation.runOnMainSync { view.getGlobalVisibleRect(visible) }
            view to visible
        }.filter { (_, visible) -> visible.contains(center.centerX(), center.centerY()) }
            .sortedByDescending { (_, visible) -> visible.width() * visible.height() }
            .map { it.first }
        return onScreen.take(1).firstNotNullOfOrNull { view ->
            val result = AtomicReference<String>()
            val done = CountDownLatch(1)
            instrumentation.runOnMainSync { view.evaluateJavascript(script) { result.set(it); done.countDown() } }
            if (done.await(2, TimeUnit.SECONDS)) result.get()?.takeIf { it != "null" && it != "\"\"" } else null
        }.orEmpty()
    }

    private fun collectWebViews(view: View, found: MutableList<WebView>) {
        if (view is WebView && view.isShown && view.alpha > 0 && view.getGlobalVisibleRect(Rect())) found += view
        if (view is ViewGroup) for (index in 0 until view.childCount) collectWebViews(view.getChildAt(index), found)
    }

    private fun awaitFocus(reader: ReaderActivity) =
        awaitCondition("the reader window to have input focus") {
            var focused = false
            instrumentation.runOnMainSync { focused = reader.hasWindowFocus() }
            focused
        }

    private fun press(reader: ReaderActivity, keyCode: Int) {
        awaitFocus(reader)
        instrumentation.sendKeyDownUpSync(keyCode)
    }

    private fun tapRightEdge(reader: ReaderActivity) {
        awaitFocus(reader)
        val bounds = Rect()
        instrumentation.runOnMainSync { reader.window.decorView.getGlobalVisibleRect(bounds) }
        val x = bounds.left + bounds.width() * 0.92f
        val y = bounds.exactCenterY()
        val down = SystemClock.uptimeMillis()
        listOf(MotionEvent.ACTION_DOWN to down, MotionEvent.ACTION_UP to down + 80).forEach { (action, time) ->
            val event = MotionEvent.obtain(down, time, action, x, y, 0).apply { source = InputDevice.SOURCE_TOUCHSCREEN }
            try {
                assertTrue("The tap at ($x, $y) was not delivered", instrumentation.uiAutomation.injectInputEvent(event, true))
            } finally {
                event.recycle()
            }
        }
    }

    private fun awaitCondition(description: String, timeoutMs: Long = 30_000, condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + timeoutMs
        while (SystemClock.elapsedRealtime() < deadline) {
            if (condition()) return
            SystemClock.sleep(100)
        }
        assertTrue("Timed out waiting for $description", condition())
    }

    private fun readerState(reader: ReaderActivity): ReaderState {
        val found = AtomicReference<ReaderState>()
        instrumentation.runOnMainSync { found.set(ViewModelProvider(reader)[ReaderViewModel::class.java].state.value) }
        return found.get()
    }

    private fun displayCapture(name: String, reader: Boolean = true) {
        if (reader) assertEquals("the preparing screen is gone", 0, compose.onAllNodesWithText("Opening", substring = true).fetchSemanticsNodes().size)
        instrumentation.waitForIdleSync()
        val image = requireNotNull(instrumentation.uiAutomation.takeScreenshot())
        try {
            evidence("$name inked rows ${"%.3f".format(textRows(image))} (not asserted)")
            val directory = outputDirectory() ?: return
            File(directory, name).outputStream().use { check(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
        } finally {
            image.recycle()
        }
    }

    private fun coverScreenshot(reader: ReaderActivity, name: String) {
        assertTrue("reader state ${readerState(reader)}", readerState(reader) is ReaderState.Ready)
        val started = SystemClock.elapsedRealtime()
        val framesAtStart = framesRendered()
        var shown: Bitmap? = null
        var waiting = 0
        awaitCondition("the cover drawn on the display for $name", COVER_TIMEOUT_MS) {
            compose.waitForIdle()
            val image = instrumentation.uiAutomation.takeScreenshot() ?: return@awaitCondition false
            val rows = textRows(image)
            val ok = rows >= MIN_COVER_ROWS
            if (ok) shown = image else image.recycle().also { if (waiting++ == 0) evidence("$name not drawn yet: inked rows ${"%.3f".format(rows)}; frames $framesAtStart") }
            ok
        }
        evidence("$name drawn after ${SystemClock.elapsedRealtime() - started}ms without input; frames $framesAtStart -> ${framesRendered()}")
        val bitmap = requireNotNull(shown)
        try {
            evidence("$name inked rows ${"%.3f".format(textRows(bitmap))}")
            val directory = outputDirectory() ?: return
            File(directory, name).outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)) }
        } finally {
            bitmap.recycle()
        }
    }

    private fun framesRendered(): String =
        shell("dumpsys gfxinfo ${app.packageName}").lineSequence().filter { "Total frames rendered" in it }.joinToString("|") { it.trim() }

    private fun readerScreenshot(reader: ReaderActivity, name: String) {
        assertTrue("reader state ${readerState(reader)}", readerState(reader) is ReaderState.Ready)
        assertEquals("the preparing screen is gone", 0, compose.onAllNodesWithText("Opening", substring = true).fetchSemanticsNodes().size)
        awaitCondition("a painted page of text in the reader's window for $name") {
            compose.waitForIdle()
            captureWindow(reader)?.let { image -> textRows(image).also { image.recycle() } >= MIN_TEXT_ROWS } == true
        }
        var shown: Bitmap? = null
        awaitCondition("a page of text on the display for $name") {
            compose.waitForIdle()
            val image = instrumentation.uiAutomation.takeScreenshot() ?: return@awaitCondition false
            val ok = textRows(image) >= MIN_TEXT_ROWS
            if (ok) shown = image else image.recycle()
            ok
        }
        val bitmap = requireNotNull(shown)
        try {
            evidence("$name inked rows ${"%.3f".format(textRows(bitmap))}")
            val directory = outputDirectory() ?: return
            File(directory, name).outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)) }
        } finally {
            bitmap.recycle()
        }
    }

    private fun captureWindow(reader: ReaderActivity): Bitmap? {
        var bitmap: Bitmap? = null
        val result = AtomicInteger(-1)
        val copied = CountDownLatch(1)
        instrumentation.runOnMainSync {
            val view = reader.window.decorView
            if (view.width == 0 || view.height == 0) {
                copied.countDown()
                return@runOnMainSync
            }
            val image = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
            bitmap = image
            PixelCopy.request(reader.window, image, { code -> result.set(code); copied.countDown() }, Handler(Looper.getMainLooper()))
        }
        if (copied.await(3, TimeUnit.SECONDS) && result.get() == PixelCopy.SUCCESS) return bitmap
        bitmap?.recycle()
        return null
    }

    private fun textRows(image: Bitmap): Double {
        var rows = 0
        var inked = 0
        for (y in image.height / 10 until image.height * 9 / 10 step 4) {
            rows++
            var ink = 0
            for (x in image.width / 10 until image.width * 9 / 10 step 2) {
                val pixel = image.getPixel(x, y)
                if ((pixel shr 16 and 255) < 120 && (pixel shr 8 and 255) < 120 && (pixel and 255) < 120) ink++
            }
            if (ink >= 3) inked++
        }
        return inked.toDouble() / rows
    }

    private fun shell(command: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(instrumentation.uiAutomation.executeShellCommand(command)).use { it.readBytes().decodeToString() }

    private companion object {
        const val FULL_SCREEN_HINT = "immersive_mode_confirmations"
        const val MIN_TEXT_ROWS = 0.3
        const val MIN_COVER_ROWS = 0.15
        const val COVER_TIMEOUT_MS = 30_000L
        const val MAX_TURNS_TO_BODY = 8

        const val LISTEN_BEFORE_PAUSE_MS = 15_000L
        const val LISTEN_AFTER_RESUME_MS = 9_000L
        const val REWIND_MS = 5_000L
        const val SYNC_SETTLE_MS = 7_000L

        const val VISIBLE_TEXT = """JSON.stringify((() => {
            const w = innerWidth, h = innerHeight, nodes = [];
            const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            for (let n = walker.nextNode(); n; n = walker.nextNode()) {
                if (!n.textContent.trim()) continue;
                const range = document.createRange(); range.selectNodeContents(n);
                const boxes = Array.from(range.getClientRects()).filter(r => r.width > 0 && r.right > 0 && r.left < w && r.bottom > 0 && r.top < h);
                if (boxes.length) nodes.push([n, boxes]);
            }
            if (!nodes.length) return ['', '', location.pathname];
            const words = (s) => s.replace(/\s+/g, ' ').trim();
            const at = (x, y) => document.caretRangeFromPoint(x, y);
            const [firstNode, firstBoxes] = nodes[0];
            const start = at(firstBoxes[0].left + 1, firstBoxes[0].top + firstBoxes[0].height / 2);
            const startOffset = start && start.startContainer === firstNode ? start.startOffset : 0;
            const [lastNode, lastBoxes] = nodes[nodes.length - 1];
            const lastBox = lastBoxes[lastBoxes.length - 1];
            const end = at(lastBox.right - 1, lastBox.top + lastBox.height / 2);
            const endOffset = end && end.startContainer === lastNode ? end.startOffset : lastNode.textContent.length;
            return [words(firstNode.textContent.slice(startOffset)).slice(0, 60), words(lastNode.textContent.slice(0, endOffset)).slice(-60), location.pathname];
        })())"""
    }
}
