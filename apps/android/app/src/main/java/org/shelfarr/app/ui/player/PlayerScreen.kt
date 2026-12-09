package org.shelfarr.app.ui.player

import android.os.SystemClock
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.currentStateAsState
import java.util.Locale
import kotlinx.coroutines.delay
import org.shelfarr.app.core.AudioChapter
import org.shelfarr.app.core.ChapterTimeline
import org.shelfarr.app.core.ListeningTime
import org.shelfarr.app.core.SyncStatus
import org.shelfarr.app.playback.PlaybackProblem
import org.shelfarr.app.playback.PlaybackSnapshot
import org.shelfarr.app.reader.ResumeChoiceDialog
import org.shelfarr.app.reader.syncProblemCopy
import org.shelfarr.app.ui.components.BookCover
import org.shelfarr.app.ui.components.LoadingState
import org.shelfarr.app.ui.components.MessageState
import org.shelfarr.app.ui.components.ShelfarrIcons
import org.shelfarr.app.ui.components.errorCopy
import org.shelfarr.app.ui.formatDuration
import org.shelfarr.app.ui.theme.ShelfarrTheme

interface PlayerControls {
    fun togglePlay()
    fun seekTo(trackIndex: Int, positionMs: Long)
    fun skipBack()
    fun skipForward()
    fun playTrack(index: Int)
    fun playChapter(chapter: AudioChapter)
    fun setSpeed(speed: Float)
    fun setSleepTimer(minutes: Int?)
}

@Composable
fun PlayerRoute(
    state: PlayerState,
    snapshot: PlaybackSnapshot,
    syncStatus: SyncStatus,
    host: String?,
    controls: PlayerControls,
    onBack: () -> Unit,
    onRetry: () -> Unit,
    onChooseResume: (keepLocal: Boolean) -> Unit,
    onKeepThisPlace: () -> Unit,
    onUseOtherPlace: () -> Unit,
) {
    Surface(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding()) {
            IconButton(onClick = onBack, modifier = Modifier.padding(4.dp)) {
                Icon(ShelfarrIcons.Back, "Back")
            }
            when (state) {
                PlayerState.Loading -> LoadingState(label = "Preparing audio")
                is PlayerState.ChooseResume -> ResumeChoiceDialog(
                    local = state.local,
                    server = state.server,
                    onKeepLocal = { onChooseResume(true) },
                    onUseServer = { onChooseResume(false) },
                )
                is PlayerState.Failed -> {
                    val copy = errorCopy(state.error, host)
                    MessageState(
                        copy.title,
                        copy.message,
                        icon = ShelfarrIcons.Offline,
                        action = if (copy.retryable) "Try again" else null,
                        onAction = onRetry,
                    )
                }
                PlayerState.NoAudio -> MessageState(
                    "Nothing to play",
                    "This publication has no audio file the app can play.",
                )
                is PlayerState.Active -> if (snapshot.isLoaded) {
                    PlayerContent(snapshot, syncProblemCopy(syncStatus) ?: state.notice, controls)
                } else {
                    MessageState(
                        "Playback stopped",
                        "Open this audiobook again to carry on.",
                        action = "Reload",
                        onAction = onRetry,
                    )
                }
            }
        }
        (syncStatus as? SyncStatus.Conflict)?.let { conflict ->
            conflict.local?.let { local ->
                ResumeChoiceDialog(local, conflict.server, onKeepThisPlace, onUseOtherPlace)
            }
        }
    }
}

private enum class PlayerSheet { NONE, CONTENTS, SPEED, SLEEP }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PlayerContent(
    snapshot: PlaybackSnapshot,
    notice: String?,
    controls: PlayerControls,
    clock: () -> Long = SystemClock::uptimeMillis,
) {
    if (snapshot.publication == null) return
    var sheet by remember { mutableStateOf(PlayerSheet.NONE) }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val compact = maxHeight < 520.dp || maxWidth < 360.dp
        val sideBySide = maxHeight < 460.dp && maxWidth >= 540.dp
        val gutter = if (compact) 16.dp else 28.dp
        if (sideBySide) {
            Row(
                Modifier.fillMaxSize().padding(horizontal = gutter),
                horizontalArrangement = Arrangement.spacedBy(24.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                PlayerTitle(snapshot, notice, compact, Modifier.weight(1f))
                PlaybackControls(snapshot, controls, compact, clock, Modifier.weight(1.35f)) { sheet = it }
            }
        } else {
            Column(
                Modifier.fillMaxSize().padding(horizontal = gutter),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
            ) {
                PlayerTitle(snapshot, notice, compact, Modifier.weight(1f, fill = false))
                PlaybackControls(snapshot, controls, compact, clock) { sheet = it }
            }
        }
    }

    if (sheet != PlayerSheet.NONE) {
        ModalBottomSheet(onDismissRequest = { sheet = PlayerSheet.NONE }) {
            when (sheet) {
                PlayerSheet.CONTENTS -> ContentsSheet(snapshot, controls) { sheet = PlayerSheet.NONE }
                PlayerSheet.SPEED -> ChoiceSheet(
                    "Playback speed",
                    SPEEDS,
                    snapshot.speed,
                    ::speedLabel,
                ) {
                    controls.setSpeed(it)
                    sheet = PlayerSheet.NONE
                }
                PlayerSheet.SLEEP -> SleepSheet(snapshot.sleepTimerEndsAtMs, clock) {
                    controls.setSleepTimer(it)
                    sheet = PlayerSheet.NONE
                }
                PlayerSheet.NONE -> Unit
            }
        }
    }
}

@Composable
private fun PlayerTitle(snapshot: PlaybackSnapshot, notice: String?, compact: Boolean, modifier: Modifier) {
    val publication = requireNotNull(snapshot.publication)
    val coverGap = if (compact) 10.dp else 24.dp
    Column(modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        BoxWithConstraints(Modifier.weight(1f, fill = false).fillMaxWidth(), contentAlignment = Alignment.Center) {
            val available = (maxHeight - coverGap).coerceAtLeast(0.dp)
            val coverSize = minOf((maxWidth - 16.dp).coerceAtLeast(0.dp), available, 420.dp)
            if (coverSize >= 48.dp) {
                BookCover(publication, Modifier.padding(bottom = coverGap).size(coverSize), corner = 8.dp, elevation = 12.dp)
            }
        }
        Text(
            publication.title,
            style = if (compact) MaterialTheme.typography.titleMedium else MaterialTheme.typography.headlineSmall,
            textAlign = TextAlign.Center,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        publication.author?.let {
            Text(
                it,
                style = MaterialTheme.typography.bodyMedium,
                color = ShelfarrTheme.extended.inkMuted,
                textAlign = TextAlign.Center,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        placeLine(snapshot)?.let {
            Text(
                it,
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.primary,
                textAlign = TextAlign.Center,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = if (compact) 4.dp else 8.dp),
            )
        }
        val message = snapshot.problem?.let(::problemCopy) ?: notice
            ?: "Playing the download on this device".takeIf { snapshot.fromDevice }
        message?.let {
            Text(
                it,
                style = MaterialTheme.typography.bodySmall,
                color = if (snapshot.problem != null) MaterialTheme.colorScheme.error else ShelfarrTheme.extended.inkMuted,
                textAlign = TextAlign.Center,
                maxLines = if (compact) 2 else 3,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = if (compact) 4.dp else 10.dp),
            )
        }
    }
}

@Composable
private fun PlaybackControls(
    snapshot: PlaybackSnapshot,
    controls: PlayerControls,
    compact: Boolean,
    clock: () -> Long,
    modifier: Modifier = Modifier,
    openSheet: (PlayerSheet) -> Unit,
) {
    BoxWithConstraints(modifier.fillMaxWidth().padding(top = if (compact) 2.dp else 12.dp, bottom = if (compact) 0.dp else 12.dp)) {
        val showLabels = maxWidth.value / LocalDensity.current.fontScale >= 280
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            Scrubber(snapshot, controls, compact)
            Spacer(Modifier.height(if (compact) 4.dp else 8.dp))
            Transport(snapshot, controls, compact)
            Spacer(Modifier.height(if (compact) 0.dp else 12.dp))

            val quiet = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.onBackground)
            FlowRow(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceEvenly,
                itemVerticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(onClick = { openSheet(PlayerSheet.SPEED) }, colors = quiet) {
                    Text(
                        speedLabel(snapshot.speed),
                        style = MaterialTheme.typography.labelLarge,
                        maxLines = 1,
                        softWrap = false,
                    )
                }
                val sleepLeft = rememberSleepRemainingMs(snapshot.sleepTimerEndsAtMs, clock)?.let(ListeningTime::sleepCountdown)
                if (sleepLeft == null) {
                    PlayerOption("Sleep", ShelfarrIcons.Moon, showLabels) { openSheet(PlayerSheet.SLEEP) }
                } else if (showLabels) {
                    PlayerOption(
                        sleepLeft,
                        ShelfarrIcons.Moon,
                        showLabel = true,
                        description = "Sleep timer, $sleepLeft remaining",
                        color = MaterialTheme.colorScheme.primary,
                        tabular = true,
                    ) { openSheet(PlayerSheet.SLEEP) }
                } else {
                    TextButton(
                        onClick = { openSheet(PlayerSheet.SLEEP) },
                        colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.primary),
                        modifier = Modifier.semantics { contentDescription = "Sleep timer, $sleepLeft remaining" },
                    ) {
                        Text(
                            sleepLeft,
                            style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"),
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }
                if (snapshot.tracks.size > 1 || snapshot.chapters.isNotEmpty()) {
                    PlayerOption(
                        if (snapshot.chapters.isNotEmpty()) "Chapters" else "Tracks", ShelfarrIcons.Contents, showLabels,
                    ) { openSheet(PlayerSheet.CONTENTS) }
                }
            }
        }
    }
}

@Composable
private fun PlayerOption(
    label: String,
    icon: ImageVector,
    showLabel: Boolean,
    description: String? = null,
    color: Color = MaterialTheme.colorScheme.onBackground,
    tabular: Boolean = false,
    onClick: () -> Unit,
) {
    if (showLabel) {
        TextButton(
            onClick = onClick,
            colors = ButtonDefaults.textButtonColors(contentColor = color),
            modifier = if (description != null) Modifier.semantics { contentDescription = description } else Modifier,
        ) {
            Icon(icon, null, modifier = Modifier.size(18.dp))
            Text(
                label,
                style = MaterialTheme.typography.labelLarge.let { if (tabular) it.copy(fontFeatureSettings = "tnum") else it },
                modifier = Modifier.padding(start = 6.dp),
            )
        }
    } else {
        IconButton(onClick = onClick) { Icon(icon, description ?: label, tint = color) }
    }
}

@Composable
private fun rememberSleepRemainingMs(endsAtMs: Long?, clock: () -> Long): Long? {
    val now by rememberUpdatedState(clock)
    val resumed by LocalLifecycleOwner.current.lifecycle.currentStateAsState()
    val active = resumed.isAtLeast(Lifecycle.State.RESUMED)
    var remaining by remember(endsAtMs) { mutableStateOf(ListeningTime.sleepRemainingMs(endsAtMs, now())) }
    LaunchedEffect(endsAtMs, active) {
        while (true) {
            val left = ListeningTime.sleepRemainingMs(endsAtMs, now())
            remaining = left
            if (left == null || !active) break
            delay(ListeningTime.nextTickMs(left))
        }
    }
    return remaining
}

@Composable
private fun SleepSheet(endsAtMs: Long?, clock: () -> Long, onSelect: (Int) -> Unit) {
    val left = rememberSleepRemainingMs(endsAtMs, clock)?.let(ListeningTime::sleepCountdown)
    Column(Modifier.navigationBarsPadding().padding(bottom = 16.dp)) {
        Text(
            "Sleep timer",
            style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.padding(start = 24.dp, end = 24.dp, bottom = if (left == null) 8.dp else 2.dp),
        )
        if (left != null) {
            Text(
                "Pausing in $left",
                style = MaterialTheme.typography.titleMedium.copy(fontFeatureSettings = "tnum"),
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier.padding(start = 24.dp, end = 24.dp, bottom = 8.dp),
            )
        }
        SLEEP_MINUTES.forEach { minutes ->
            val label = when {
                minutes > 0 -> "$minutes minutes"
                left != null -> "Turn off"
                else -> "Off"
            }
            SheetRow(label, null, false) { onSelect(minutes) }
        }
    }
}

private val SPEEDS = listOf(0.8f, 1f, 1.2f, 1.5f, 1.75f, 2f, 2.5f, 3f)
private val SLEEP_MINUTES = listOf(0, 15, 30, 45, 60)

private fun speedLabel(speed: Float): String = String.format(Locale.getDefault(), "%.2f", speed)
    .trimEnd('0')
    .trimEnd('.', ',')
    .let { if (it.contains('.') || it.contains(',')) it else "$it.0" } + "×"

private val AUDIO_EXTENSION = Regex("\\.(mp3|m4b|m4a|flac|ogg|opus|aac|wav|wma|mp4)$", RegexOption.IGNORE_CASE)

internal fun trackDisplayTitle(filename: String): String = filename.trim().replace(AUDIO_EXTENSION, "").trim()

private fun placeLine(snapshot: PlaybackSnapshot): String? {
    val chapter = snapshot.activeChapter
    if (chapter != null) return chapter.title
    if (snapshot.tracks.size <= 1) return null
    val name = snapshot.tracks.getOrNull(snapshot.trackIndex)?.let { trackDisplayTitle(it.filename) }.orEmpty()
    return name.ifEmpty { "Track ${snapshot.trackIndex + 1} of ${snapshot.tracks.size}" }
}

private fun problemCopy(problem: PlaybackProblem): String = when (problem) {
    PlaybackProblem.CONNECTION -> "Lost the connection to your server. Press play to try again."
    PlaybackProblem.SIGN_IN -> "Your sign-in has ended, so audio can't load."
    PlaybackProblem.UNSUPPORTED -> "This device can't play this audio file."
    PlaybackProblem.UNAVAILABLE -> "Your server couldn't provide this file."
}

@Composable
private fun Transport(snapshot: PlaybackSnapshot, controls: PlayerControls, compact: Boolean) {
    val chapters = snapshot.chapters
    val hasPrevious = chapters.isNotEmpty() || snapshot.trackIndex > 0
    val nextChapter = chapters.getOrNull(snapshot.chapterIndex + 1)
    val hasNext = nextChapter != null || snapshot.trackIndex < snapshot.tracks.lastIndex
    val canStep = chapters.isNotEmpty() || snapshot.tracks.size > 1

    Row(
        Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (canStep) {
            IconButton(
                onClick = {
                    if (chapters.isNotEmpty()) {
                        val index = (snapshot.chapterIndex - 1).coerceAtLeast(0)
                        controls.playChapter(chapters[index])
                    } else {
                        controls.playTrack(snapshot.trackIndex - 1)
                    }
                },
                enabled = hasPrevious,
            ) { Icon(ShelfarrIcons.PreviousTrack, "Previous") }
        }
        SkipButton(ShelfarrIcons.SkipBack, "15", "Back 15 seconds", compact, controls::skipBack)

        Box(
            Modifier
                .size(if (compact) 56.dp else 76.dp)
                .clip(CircleShape)
                .background(MaterialTheme.colorScheme.primary)
                .clickable(role = Role.Button, onClick = controls::togglePlay)
                .semantics {
                    contentDescription = if (snapshot.isPlaying) "Pause" else "Play"
                },
            contentAlignment = Alignment.Center,
        ) {
            if (snapshot.isBuffering) {
                CircularProgressIndicator(
                    color = MaterialTheme.colorScheme.onPrimary,
                    strokeWidth = 2.dp,
                    modifier = Modifier.size(28.dp),
                )
            } else {
                Icon(
                    if (snapshot.isPlaying) ShelfarrIcons.Pause else ShelfarrIcons.Play,
                    null,
                    tint = MaterialTheme.colorScheme.onPrimary,
                    modifier = Modifier.size(34.dp),
                )
            }
        }

        SkipButton(ShelfarrIcons.SkipForward, "30", "Forward 30 seconds", compact, controls::skipForward)
        if (canStep) {
            IconButton(
                onClick = {
                    if (nextChapter != null) {
                        controls.playChapter(nextChapter)
                    } else {
                        controls.playTrack(snapshot.trackIndex + 1)
                    }
                },
                enabled = hasNext,
            ) { Icon(ShelfarrIcons.NextTrack, "Next") }
        }
    }
}

@Composable
private fun SkipButton(icon: ImageVector, label: String, description: String, compact: Boolean, onClick: () -> Unit) {
    Box(
        Modifier
            .size(if (compact) 48.dp else 56.dp)
            .clip(CircleShape)
            .clickable(role = Role.Button, onClick = onClick)
            .semantics { contentDescription = description },
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, null, modifier = Modifier.size(34.dp))
        Text(label, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(top = 7.dp))
    }
}

@Composable
private fun ContentsSheet(snapshot: PlaybackSnapshot, controls: PlayerControls, onDone: () -> Unit) {
    val chapters = snapshot.chapters
    val showTracks = chapters.isEmpty() || snapshot.tracks.size > 1
    Column(Modifier.navigationBarsPadding()) {
        Text(
            if (chapters.isNotEmpty()) "Chapters" else "Tracks",
            style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.padding(start = 24.dp, end = 24.dp, bottom = 8.dp),
        )
        LazyColumn(contentPadding = PaddingValues(bottom = 24.dp)) {
            if (chapters.isNotEmpty()) {
                itemsIndexed(chapters) { index, chapter ->
                    SheetRow(
                        title = chapter.title ?: "Chapter ${index + 1}",
                        trailing = ChapterTimeline.span(chapters, index, snapshot.trackDurationMs)?.durationMs?.let(::formatDuration),
                        selected = index == snapshot.activeChapter?.index,
                    ) {
                        controls.playChapter(chapter)
                        onDone()
                    }
                }
            }
            if (showTracks) {
                if (chapters.isNotEmpty()) {
                    item {
                        Text("Tracks", style = MaterialTheme.typography.titleMedium, modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp))
                    }
                }
                itemsIndexed(snapshot.tracks) { index, asset ->
                    SheetRow(
                        title = trackDisplayTitle(asset.filename).ifEmpty { "Track ${index + 1}" },
                        trailing = null,
                        selected = index == snapshot.trackIndex,
                    ) {
                        controls.playTrack(index)
                        onDone()
                    }
                }
            }
        }
    }
}

@Composable
private fun <T> ChoiceSheet(
    title: String,
    options: List<T>,
    selected: T?,
    label: (T) -> String,
    onSelect: (T) -> Unit,
) {
    Column(Modifier.navigationBarsPadding().padding(bottom = 16.dp)) {
        Text(
            title,
            style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.padding(start = 24.dp, end = 24.dp, bottom = 8.dp),
        )
        options.forEach { option ->
            SheetRow(label(option), null, option == selected) { onSelect(option) }
        }
    }
}

@Composable
private fun SheetRow(title: String, trailing: String?, selected: Boolean, onClick: () -> Unit) {
    Row(
        Modifier
            .fillMaxWidth()
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = 24.dp, vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            title,
            style = MaterialTheme.typography.bodyMedium,
            color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        trailing?.let {
            Text(it, style = MaterialTheme.typography.bodySmall, color = ShelfarrTheme.extended.inkMuted)
        }
        if (selected) {
            Icon(
                ShelfarrIcons.Check,
                "Selected",
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.padding(start = 12.dp).size(20.dp),
            )
        }
    }
}

@Composable
fun MiniPlayer(snapshot: PlaybackSnapshot, onOpen: () -> Unit, onToggle: () -> Unit, modifier: Modifier = Modifier) {
    val publication = snapshot.publication ?: return
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainer,
        modifier = modifier
            .fillMaxWidth()
            .clickable(role = Role.Button, onClick = onOpen)
            .semantics {
                contentDescription = if (snapshot.narration != null) {
                    "Reading along: ${publication.title}. Open the book."
                } else {
                    "Now playing: ${publication.title}. Open player."
                }
            },
    ) {
        Column {
            val fraction = if (snapshot.durationMs > 0) snapshot.positionMs.toFloat() / snapshot.durationMs else 0f
            Box(Modifier.fillMaxWidth().height(2.dp).background(ShelfarrTheme.extended.hairline)) {
                Box(
                    Modifier
                        .fillMaxWidth(fraction.coerceIn(0f, 1f))
                        .height(2.dp)
                        .background(MaterialTheme.colorScheme.primary),
                )
            }
            Row(
                Modifier.padding(start = 16.dp, end = 8.dp, top = 8.dp, bottom = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(Modifier.width(40.dp)) { BookCover(publication, Modifier.fillMaxWidth(), elevation = 1.dp) }
                Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
                    Text(publication.title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    publication.author?.let {
                        Text(
                            it,
                            style = MaterialTheme.typography.bodySmall,
                            color = ShelfarrTheme.extended.inkMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                IconButton(onClick = onToggle) {
                    if (snapshot.isBuffering) {
                        CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                    } else {
                        Icon(
                            if (snapshot.isPlaying) ShelfarrIcons.Pause else ShelfarrIcons.Play,
                            if (snapshot.isPlaying) "Pause" else "Play",
                        )
                    }
                }
            }
        }
    }
}
