package org.shelfarr.app.transfer

import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.util.Log
import androidx.annotation.ChecksSdkIntAtLeast
import androidx.core.content.ContextCompat

enum class TransferHostKind { NONE, USER_INITIATED_JOB, JOB, JOB_AND_SERVICE }

class TransferScheduler(
    private val context: Context,
    private val isVisible: () -> Boolean,
    private val preferences: SharedPreferences,
    private val sdkInt: Int = Build.VERSION.SDK_INT,
) : RetryBudget {
    private val jobs: JobScheduler = context.getSystemService(JobScheduler::class.java)

    fun hasScheduledWork(): Boolean = jobs.getPendingJob(JOB_ID) != null

    @Synchronized
    fun request(estimatedBytes: Long): TransferHostKind {
        val visible = isVisible()
        if (visible) reset()
        val pending = jobs.getPendingJob(JOB_ID)
        if (atLeast(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)) {
            if (pending != null && pending.isUserInitiated) return TransferHostKind.USER_INITIATED_JOB
            if (visible && schedule(userInitiated = true, estimatedBytes)) return TransferHostKind.USER_INITIATED_JOB
            if (pending != null) return TransferHostKind.JOB
            return if (schedule(userInitiated = false, estimatedBytes)) TransferHostKind.JOB else TransferHostKind.NONE
        }
        val scheduled = pending != null || schedule(userInitiated = false, estimatedBytes)
        val serviceStarted = visible && startService()
        return when {
            serviceStarted -> TransferHostKind.JOB_AND_SERVICE
            scheduled -> TransferHostKind.JOB
            else -> TransferHostKind.NONE
        }
    }

    fun cancel() {
        jobs.cancel(JOB_ID)
        context.stopService(Intent(context, DownloadForegroundService::class.java))
    }

    private fun schedule(userInitiated: Boolean, estimatedBytes: Long): Boolean {
        val builder = JobInfo.Builder(JOB_ID, ComponentName(context, DownloadJobService::class.java))
            .setPersisted(true)
            .setBackoffCriteria(BACKOFF_MS, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
        if (atLeast(Build.VERSION_CODES.P)) {
            builder.setRequiredNetwork(NetworkRequest.Builder()
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build())
        } else {
            builder.setMinimumLatency(1_000)
        }
        if (estimatedBytes > 0 && atLeast(Build.VERSION_CODES.P)) {
            builder.setEstimatedNetworkBytes(estimatedBytes, 0)
        }
        if (userInitiated && atLeast(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)) builder.setUserInitiated(true)
        return try {
            val result = jobs.schedule(builder.build())
            if (result != JobScheduler.RESULT_SUCCESS) Log.w(TAG, "The system declined the ${if (userInitiated) "user-initiated " else ""}download job")
            result == JobScheduler.RESULT_SUCCESS
        } catch (error: SecurityException) {
            Log.w(TAG, "Not allowed to schedule the download job", error)
            false
        } catch (error: IllegalArgumentException) {
            Log.w(TAG, "The download job was rejected", error)
            false
        }
    }

    @ChecksSdkIntAtLeast(parameter = 0)
    private fun atLeast(version: Int): Boolean = sdkInt >= version

    private fun startService(): Boolean = try {
        ContextCompat.startForegroundService(context, Intent(context, DownloadForegroundService::class.java))
        true
    } catch (error: IllegalStateException) {
        Log.w(TAG, "Could not start the download service", error)
        false
    } catch (error: SecurityException) {
        Log.w(TAG, "Could not start the download service", error)
        false
    }

    @Synchronized
    override fun consume(): Boolean {
        val used = preferences.getInt(KEY_RETRIES, 0) + 1
        preferences.edit().putInt(KEY_RETRIES, used).apply()
        return used <= MAX_RETRIES
    }

    @Synchronized
    override fun reset() {
        if (preferences.getInt(KEY_RETRIES, 0) != 0) preferences.edit().putInt(KEY_RETRIES, 0).apply()
    }

    companion object {
        private const val TAG = "ShelfarrTransfers"
        const val JOB_ID = 4_100
        private const val BACKOFF_MS = 30_000L
        private const val KEY_RETRIES = "transfer_retries"

        const val MAX_RETRIES = 6
    }
}
