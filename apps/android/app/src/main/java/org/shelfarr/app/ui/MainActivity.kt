package org.shelfarr.app.ui

import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.launch
import org.shelfarr.app.ShelfarrApplication
import org.shelfarr.app.core.ConnectLink
import org.shelfarr.app.core.ServerAddress
import org.shelfarr.app.ui.theme.ShelfarrTheme

class MainActivity : ComponentActivity() {
    private val requestedScreen = MutableStateFlow<AppScreen?>(null)

    private val connectRequest = MutableStateFlow<ServerAddress?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) window.isNavigationBarContrastEnforced = false
        val container = (application as ShelfarrApplication).container
        if (savedInstanceState == null) {
            handle(intent)
        } else {
            savedInstanceState.getString(STATE_CONNECT)?.let { ServerAddress.restore(it) }?.let { connectRequest.value = it }
        }
        setContent {
            val appearance by container.appearance.collectAsState()
            ShelfarrTheme(appearance) { ShelfarrApp(container, requestedScreen, connectRequest) }
        }
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.RESUMED) {
                container.updater.confirmation.filterNotNull().collect { pending ->
                    container.updater.confirmationShown(pending.sessionId)
                    try {
                        startActivity(pending.intent)
                    } catch (_: ActivityNotFoundException) {
                        container.updater.cancelInstall()
                    } catch (_: SecurityException) {
                        container.updater.cancelInstall()
                    }
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handle(intent)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        connectRequest.value?.let { outState.putString(STATE_CONNECT, it.display) }
    }

    private fun handle(intent: Intent?) {
        if (intent?.action == ACTION_OPEN_DOWNLOADS) requestedScreen.value = AppScreen.DOWNLOADS
        val fromHistory = intent != null && intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        if (!fromHistory) ConnectLink.parse(intent?.action, intent?.dataString)?.let { connectRequest.value = it }
    }

    companion object {
        const val ACTION_OPEN_DOWNLOADS = "org.shelfarr.app.action.OPEN_DOWNLOADS"
        private const val STATE_CONNECT = "connect_request"
    }
}

enum class AppScreen { DOWNLOADS }
