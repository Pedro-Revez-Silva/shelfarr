package org.shelfarr.app.update

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.shelfarr.app.ShelfarrApplication

data class InstallStatus(
    val sessionId: Int,
    val code: Int,
    val confirmation: Intent? = null,
)

interface PackageSessionInstaller {
    fun canRequestInstalls(): Boolean

    suspend fun commit(apk: File, onCreated: (Int) -> Unit)

    fun isOpen(sessionId: Int): Boolean

    fun abandon(sessionId: Int)

    fun abandonOthers(keep: Int?)
}

class AndroidSessionInstaller(private val context: Context) : PackageSessionInstaller {
    private val installer: PackageInstaller get() = context.packageManager.packageInstaller

    override fun canRequestInstalls(): Boolean = context.packageManager.canRequestPackageInstalls()

    override suspend fun commit(apk: File, onCreated: (Int) -> Unit) = withContext(Dispatchers.IO) {
        val operation = currentCoroutineContext()
        operation.ensureActive()
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(apk.length())
            setInstallReason(PackageManager.INSTALL_REASON_USER)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED)
            }
        }
        val sessionId = try {
            installer.createSession(params)
        } catch (error: Exception) {
            when (error) {
                is IOException, is SecurityException, is IllegalStateException, is IllegalArgumentException ->
                    throw UpdateException(UpdateProblem.INSTALL_FAILED, "Android couldn't start the installation", error)
                else -> throw error
            }
        }
        try {
            operation.ensureActive()
            onCreated(sessionId)
            installer.openSession(sessionId).use { session ->
                apk.inputStream().use { input ->
                    session.openWrite("shelfarr.apk", 0, apk.length()).use { output ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            operation.ensureActive()
                            val count = input.read(buffer)
                            if (count < 0) break
                            output.write(buffer, 0, count)
                        }
                        operation.ensureActive()
                        session.fsync(output)
                    }
                }
                operation.ensureActive()
                session.commit(statusReceiver(sessionId).intentSender)
            }
        } catch (error: Exception) {
            runCatching { installer.abandonSession(sessionId) }
            when (error) {
                is CancellationException -> throw error
                is IOException, is SecurityException, is IllegalStateException, is IllegalArgumentException ->
                    throw UpdateException(UpdateProblem.INSTALL_FAILED, "Android couldn't take the update file", error)
                else -> throw error
            }
        }
    }

    private fun statusReceiver(sessionId: Int): PendingIntent {
        val intent = Intent(context, UpdateInstallReceiver::class.java)
            .setAction(UpdateInstallReceiver.ACTION_STATUS)
            .setPackage(context.packageName)
        val mutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        return PendingIntent.getBroadcast(context, sessionId, intent, PendingIntent.FLAG_UPDATE_CURRENT or mutable)
    }

    override fun isOpen(sessionId: Int): Boolean = installer.getSessionInfo(sessionId) != null

    override fun abandon(sessionId: Int) {
        try {
            installer.abandonSession(sessionId)
        } catch (_: SecurityException) {
        }
    }

    override fun abandonOthers(keep: Int?) {
        installer.mySessions.filter { it.sessionId != keep }.forEach { abandon(it.sessionId) }
    }
}

class UpdateInstallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_STATUS) return
        val sessionId = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
        val code = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        Log.i(TAG, "Install session $sessionId status $code: ${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}")
        val confirmation = if (code == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_INTENT)
            }
        } else {
            null
        }
        val application = context.applicationContext as? ShelfarrApplication ?: return
        val pending = goAsync()
        application.container.updater.onInstallStatus(InstallStatus(sessionId, code, confirmation))
            .invokeOnCompletion { pending.finish() }
    }

    companion object {
        const val ACTION_STATUS = "org.shelfarr.app.action.UPDATE_INSTALL_STATUS"
        private const val TAG = "ShelfarrUpdater"
    }
}
