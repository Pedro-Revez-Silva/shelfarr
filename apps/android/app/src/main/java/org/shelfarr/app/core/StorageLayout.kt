package org.shelfarr.app.core

import android.content.Context
import java.io.File

object StorageLayout {
    const val PREFERENCES = "preferences"
    const val KEY_APPEARANCE = "appearance"
    const val KEY_AUDIOBOOK_PAUSE_REWIND = "audiobook_pause_rewind_seconds"
    const val KEY_AUDIOBOOK_REOPEN_REWIND = "audiobook_reopen_rewind_seconds"
    const val KEY_ASKED_NOTIFICATIONS = "asked_notifications"
    const val KEY_READER_SETTINGS = "reader_settings"
    const val KEY_AUTO_DOWNLOAD_UPDATES = "auto_download_updates"

    const val SECURE_DIRECTORY = "secure"

    const val KEYSTORE_ALIAS = "shelfarr.session.v1"

    const val UPDATES_DIRECTORY = "updates"

    const val ACCOUNTS_DIRECTORY = "accounts"
    const val PROGRESS_FILE = "progress.json"
    const val DOWNLOADS_DIRECTORY = "downloads"
    const val LIBRARY_FILE = "library.json"

    const val EPUB_CACHE_DIRECTORY = "epub"
    const val COVER_CACHE_DIRECTORY = "covers"

    fun secureDirectory(context: Context): File = File(context.noBackupFilesDir, SECURE_DIRECTORY)

    fun updatesDirectory(context: Context): File = File(context.noBackupFilesDir, UPDATES_DIRECTORY)

    fun accountDirectory(context: Context, accountKey: String): File =
        File(context.filesDir, "$ACCOUNTS_DIRECTORY/$accountKey")
}
