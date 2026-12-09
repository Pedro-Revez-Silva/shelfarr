package org.shelfarr.app.ui.settings

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt
import org.shelfarr.app.core.Session
import org.shelfarr.app.playback.AudiobookResumeSettings
import org.shelfarr.app.ui.components.ShelfarrIcons
import org.shelfarr.app.ui.theme.AppearanceMode
import org.shelfarr.app.ui.theme.ShelfarrTheme
import org.shelfarr.app.update.UpdateState

const val BETA_NOTE = "Early beta build under active development. Expect bugs and rough edges."

@Composable
fun SettingsScreen(
    session: Session,
    appearance: AppearanceMode,
    version: String,
    disconnecting: Boolean,
    onAppearance: (AppearanceMode) -> Unit,
    onDisconnect: () -> Unit,
    downloadsSummary: String = "Nothing downloaded",
    onDownloads: () -> Unit = {},
    update: UpdateState = UpdateState.Disabled,
    updateActions: UpdateActions = UpdateActions.None,
    nowMs: Long = System.currentTimeMillis(),
    autoDownloadUpdates: Boolean = false,
    audiobookResume: AudiobookResumeSettings = AudiobookResumeSettings(),
    onAudiobookResume: (AudiobookResumeSettings) -> Unit = {},
) {
    var confirming by remember { mutableStateOf(false) }

    Column(
        Modifier
            .fillMaxSize()
            .statusBarsPadding()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 20.dp),
    ) {
        Text(
            "Settings",
            style = MaterialTheme.typography.headlineLarge,
            modifier = Modifier.padding(top = 12.dp, bottom = 20.dp),
        )

        if (update != UpdateState.Disabled) {
            Section("Updates") { UpdateSection(update, nowMs, updateActions, autoDownloadUpdates) }
        }

        Section("Account") {
            Text(session.user.displayName, style = MaterialTheme.typography.titleMedium)
            session.user.username?.let {
                Text("@$it", style = MaterialTheme.typography.bodySmall, color = ShelfarrTheme.extended.inkMuted)
            }
            Spacer(Modifier.height(6.dp))
            Text(session.server.display, style = MaterialTheme.typography.bodySmall, color = ShelfarrTheme.extended.inkMuted)
        }

        Section("Appearance") {
            AppearanceMode.entries.forEach { mode ->
                Row(
                    Modifier
                        .fillMaxWidth()
                        .height(48.dp)
                        .clickable(role = Role.RadioButton) { onAppearance(mode) },
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    RadioButton(selected = mode == appearance, onClick = null)
                    Text(
                        when (mode) {
                            AppearanceMode.SYSTEM -> "Match this device"
                            AppearanceMode.LIGHT -> "Light"
                            AppearanceMode.DARK -> "Dark"
                        },
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.padding(start = 12.dp),
                    )
                }
            }
        }

        Section("Audiobook playback") {
            RewindSlider("After a pause over 30 seconds", audiobookResume.afterPauseSeconds) {
                onAudiobookResume(audiobookResume.copy(afterPauseSeconds = it))
            }
            RewindSlider("When reopening a book", audiobookResume.onReopenSeconds) {
                onAudiobookResume(audiobookResume.copy(onReopenSeconds = it))
            }
        }

        Section("On this device") {
            Row(
                Modifier
                    .fillMaxWidth()
                    .height(48.dp)
                    .clickable(role = Role.Button, onClick = onDownloads),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text("Downloads", style = MaterialTheme.typography.bodyMedium)
                    Text(downloadsSummary, style = MaterialTheme.typography.bodySmall, color = ShelfarrTheme.extended.inkMuted)
                }
                Icon(ShelfarrIcons.ChevronRight, null, tint = ShelfarrTheme.extended.inkMuted)
            }
            Spacer(Modifier.height(8.dp))
            Text(
                "Downloads stay until you remove them, and transfer while Shelfarr is open. " +
                    "Other books open from a temporary copy that Android may clear, and other audio streams from your server. " +
                    "Your reading place is kept here and syncs when you're connected.",
                style = MaterialTheme.typography.bodySmall,
                color = ShelfarrTheme.extended.inkMuted,
            )
        }

        Section("About this app") {
            Text("Shelfarr Beta", style = MaterialTheme.typography.titleMedium)
            Text("Version $version", style = MaterialTheme.typography.bodySmall, color = ShelfarrTheme.extended.inkMuted)
            Spacer(Modifier.height(6.dp))
            Text(
                BETA_NOTE,
                style = MaterialTheme.typography.bodySmall,
                color = ShelfarrTheme.extended.inkMuted,
            )
        }

        Spacer(Modifier.height(8.dp))
        OutlinedButton(
            onClick = { confirming = true },
            enabled = !disconnecting,
            border = BorderStroke(1.dp, ShelfarrTheme.extended.hairline),
            modifier = Modifier.fillMaxWidth().height(52.dp),
        ) {
            Text(
                if (disconnecting) "Disconnecting…" else "Disconnect this device",
                color = MaterialTheme.colorScheme.error,
            )
        }
        Spacer(Modifier.height(24.dp))
    }

    if (confirming) {
        AlertDialog(
            onDismissRequest = { confirming = false },
            title = { Text("Disconnect this device?") },
            text = {
                Text("This signs out, stops playback and downloads, and removes downloads, book copies and saved places from this device. Your library stays on your server.")
            },
            confirmButton = {
                TextButton(onClick = {
                    confirming = false
                    onDisconnect()
                }) { Text("Disconnect", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { confirming = false }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun RewindSlider(label: String, seconds: Int, onChange: (Int) -> Unit) {
    val max = AudiobookResumeSettings.MAX_SECONDS
    var selected by remember(seconds) { mutableStateOf(seconds.coerceIn(0, max)) }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f).padding(end = 8.dp))
        Text(
            when (selected) {
                0 -> "Off"
                1 -> "1 second"
                else -> "$selected seconds"
            },
            style = MaterialTheme.typography.labelMedium,
            color = ShelfarrTheme.extended.inkMuted,
        )
    }
    Slider(
        value = selected.toFloat(),
        onValueChange = { selected = it.roundToInt() },
        onValueChangeFinished = { onChange(selected) },
        valueRange = 0f..max.toFloat(),
        steps = max - 1,
        modifier = Modifier.semantics { contentDescription = label },
    )
}

@Composable
private fun Section(title: String, content: @Composable () -> Unit) {
    Column(Modifier.padding(bottom = 22.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(
            title,
            style = MaterialTheme.typography.labelMedium,
            color = ShelfarrTheme.extended.inkMuted,
            modifier = Modifier.semantics { heading() },
        )
        Surface(
            color = MaterialTheme.colorScheme.surfaceContainer,
            shape = MaterialTheme.shapes.large,
            border = BorderStroke(1.dp, ShelfarrTheme.extended.hairline),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(Modifier.padding(16.dp)) { content() }
        }
    }
}
