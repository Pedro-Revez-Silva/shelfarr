package org.shelfarr.app.ui.player

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.roundToLong
import org.shelfarr.app.core.ChapterTimeline
import org.shelfarr.app.core.ListeningTime
import org.shelfarr.app.playback.PlaybackSnapshot
import org.shelfarr.app.ui.components.QuietSlider
import org.shelfarr.app.ui.formatDuration
import org.shelfarr.app.ui.theme.ShelfarrTheme

private data class ScrubSegment(val trackIndex: Int, val startMs: Long, val endMs: Long, val chapterTitle: String?) {
    val lengthMs: Long get() = endMs - startMs
    val fineLengthMs: Long get() = (lengthMs / 4).coerceIn(1, 60_000)
    val range: LongRange get() = startMs..endMs

    fun atFraction(fraction: Float): Double = startMs + fraction.coerceIn(0f, 1f) * lengthMs.toDouble()

    fun fineRange(targetMs: Long): LongRange {
        val first = (targetMs - fineLengthMs / 2).coerceIn(startMs, endMs - fineLengthMs)
        return first..(first + fineLengthMs)
    }
}

private fun scrubSegment(snapshot: PlaybackSnapshot): ScrubSegment? {
    val chapter = snapshot.activeChapter
    val chapterEnd = chapter?.endMs
    if (chapter != null && chapterEnd != null) return ScrubSegment(snapshot.trackIndex, chapter.startMs, chapterEnd, chapter.title)
    val trackEnd = snapshot.trackDurationMs?.takeIf { it > 0 } ?: return null
    return ScrubSegment(snapshot.trackIndex, 0, trackEnd, chapterTitle = null)
}

private data class ScrubDrag(val segment: ScrubSegment, val targetMs: Long, val precise: Boolean = false)

@Composable
internal fun Scrubber(snapshot: PlaybackSnapshot, controls: PlayerControls, compact: Boolean) {
    val publicationId = snapshot.publication?.id
    var drag by remember(publicationId, snapshot.tracks) { mutableStateOf<ScrubDrag?>(null) }
    val current by rememberUpdatedState(snapshot)
    val actions by rememberUpdatedState(controls)
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val segment = drag?.segment ?: scrubSegment(snapshot)
    val shown = drag?.targetMs ?: segment?.let { snapshot.positionMs.coerceIn(it.range) } ?: snapshot.positionMs
    val precise = drag?.precise == true
    val range = if (precise) segment?.fineRange(shown) else segment?.range
    val elapsed = segment?.let { shown - it.startMs } ?: snapshot.activeChapter?.elapsedMs(shown) ?: shown
    val remaining = segment?.let { it.endMs - shown }
    val trackIndex = segment?.trackIndex ?: snapshot.trackIndex

    val ruler = Modifier.fillMaxWidth().pointerInput(publicationId, snapshot.tracks, rtl) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = true, pass = PointerEventPass.Initial)
            val frozen = scrubSegment(current) ?: return@awaitEachGesture
            down.consume()
            val inset = 9.dp.toPx()
            val width = (size.width - 2 * inset).coerceAtLeast(1f)
            fun fractionAt(x: Float): Float = ((x - inset) / width).let { if (rtl) 1 - it else it }
            val live = current.positionMs.coerceIn(frozen.range)
            val nearThumb = abs(fractionAt(down.position.x) - (live - frozen.startMs).toDouble() / frozen.lengthMs) * width <= inset
            var target = if (nearThumb) live.toDouble() else frozen.atFraction(fractionAt(down.position.x))
            var previousX = down.position.x
            var fine = false
            drag = ScrubDrag(frozen, target.roundToLong())
            try {
                while (true) {
                    val event = awaitPointerEvent(PointerEventPass.Initial)
                    val finger = event.changes.find { it.id == down.id } ?: break
                    if (finger.isConsumed) break
                    event.changes.forEach { it.consume() }
                    if (!finger.pressed) {
                        actions.seekTo(frozen.trackIndex, target.roundToLong())
                        break
                    }
                    val x = finger.position.x
                    if (fine) {
                        val change = (x - previousX) / width * if (rtl) -1 else 1
                        target = (target + change * frozen.fineLengthMs).coerceIn(frozen.startMs.toDouble(), frozen.endMs.toDouble())
                    } else if (down.position.y - finger.position.y >= 28.dp.toPx()) {
                        fine = true
                    } else {
                        target = frozen.atFraction(fractionAt(x))
                    }
                    previousX = x
                    drag = ScrubDrag(frozen, target.roundToLong(), fine)
                }
            } finally {
                drag = null
            }
        }
    }

    val style = (if (compact) MaterialTheme.typography.labelSmall else MaterialTheme.typography.labelMedium)
        .copy(fontFeatureSettings = "tnum")
    val muted = ShelfarrTheme.extended.inkMuted
    Column {
        Box(ruler) {
            QuietSlider(
                value = range?.let { ((shown - it.first).toDouble() / (it.last - it.first)).toFloat() } ?: 0f,
                onValueChange = { value ->
                    segment?.let { drag = ScrubDrag(it, it.atFraction(value).roundToLong()) }
                },
                onValueChangeFinished = {
                    drag?.let { controls.seekTo(it.segment.trackIndex, it.targetMs) }
                    drag = null
                },
                enabled = segment != null,
                activeColor = MaterialTheme.colorScheme.primary,
                trackColor = ShelfarrTheme.extended.hairline,
                showTicks = precise,
                modifier = Modifier.semantics {
                    contentDescription = "Position"
                    val of = "${formatDuration(elapsed)} of ${segment?.lengthMs?.let(::formatDuration) ?: "unknown length"}"
                    stateDescription = segment?.chapterTitle?.let { "$of in $it" } ?: of
                    if (segment != null) {
                        customActions = listOf(
                            CustomAccessibilityAction("Seek back one second") {
                                controls.seekTo(trackIndex, (shown - 1_000).coerceAtLeast(segment.startMs))
                                true
                            },
                            CustomAccessibilityAction("Seek forward one second") {
                                controls.seekTo(trackIndex, shown + minOf(1_000, segment.endMs - shown))
                                true
                            },
                        )
                    }
                },
            )
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            if (precise && segment != null && range != null) {
                Text(formatDuration(range.first - segment.startMs), style = style, color = muted)
                Text("Precise seek · ${formatDuration(elapsed)}", style = style, color = MaterialTheme.colorScheme.primary)
                Text(formatDuration(range.last - segment.startMs), style = style, color = muted)
            } else {
                val unit = when {
                    segment != null -> if (segment.chapterTitle != null) "chapter" else "track"
                    snapshot.activeChapter != null -> "chapter"
                    else -> "track"
                }
                val elapsedValue = formatDuration(elapsed)
                Text(
                    elapsedValue,
                    style = style,
                    color = muted,
                    modifier = Modifier.semantics { contentDescription = "$elapsedValue elapsed in $unit" },
                )
                val bookRemaining = if (segment?.chapterTitle != null || snapshot.activeChapter != null || snapshot.tracks.size > 1) {
                    val durations = snapshot.trackDurationsMs.mapIndexed { index, length ->
                        length ?: snapshot.trackDurationMs.takeIf { index == snapshot.trackIndex }
                    }
                    ChapterTimeline.bookRemainingMs(durations, trackIndex, shown)
                } else {
                    null
                }
                if (bookRemaining != null) {
                    Text(
                        ListeningTime.bookTimeLeft(bookRemaining),
                        style = style,
                        color = muted,
                        textAlign = TextAlign.Center,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f).padding(horizontal = 8.dp).semantics {
                            contentDescription = "${formatDuration(bookRemaining)} left in book"
                        },
                    )
                } else {
                    Spacer(Modifier.weight(1f))
                }
                val remainingValue = remaining?.let(::formatDuration)
                Text(
                    remainingValue?.let { "-$it" } ?: "--:--",
                    style = style,
                    color = muted,
                    modifier = Modifier.semantics {
                        contentDescription = remainingValue?.let { "$it left in $unit" } ?: "Time left in $unit unknown"
                    },
                )
            }
        }
    }
}
